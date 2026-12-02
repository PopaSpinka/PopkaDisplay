// Каким путём Mac сейчас ходит к приёмнику (docs/CABLE.md): через какой интерфейс macOS отправит пакет на его адрес
// (адрес Mac, который она выбрала бы, → интерфейс с этим адресом) и что это за интерфейс по его родословной в IOKit:
// «Mac как USB-устройство» (IOUSBDeviceInterface — провод USB до Малинки) — «USB», Wi-Fi (IO80211Controller) — «Wi‑Fi»,
// иное проводное — «провод».
import Darwin
import Foundation
import IOKit

enum NetPath {
  private static let lock = NSLock()
  private static var kinds: [String: String] = [:]

  /// Подпись пути к адресу (nil — не узнать).
  static func label(to address: String, port: UInt16 = Proto.port) -> String? {
    guard let bsd = interface(to: address, port: port) else { return nil }
    return kind(of: bsd)
  }

  /// Свой адрес Mac, с которого macOS пойдёт к этому адресу (видео на экран: экран качает файл с сервера на Mac —
  /// docs/VIDEO.md).
  static func localAddress(to address: String, port: UInt16 = Proto.port) -> String? {
    guard let me = local(to: address, port: port) else { return nil }
    var a = me.sin_addr
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
    return String(cString: buf)
  }

  private static func local(to address: String, port: UInt16) -> sockaddr_in? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var to = sockaddr_in()
    to.sin_family = sa_family_t(AF_INET)
    to.sin_port = port.bigEndian
    guard inet_pton(AF_INET, address, &to.sin_addr) == 1 else { return nil }
    // connect у UDP ничего не шлёт — только выбирает путь и свой адрес
    let ok = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0 else { return nil }
    var me = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    return me
  }

  static func interface(to address: String, port: UInt16) -> String? {
    guard let me = local(to: address, port: port) else { return nil }
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return nil }
    defer { freeifaddrs(list) }
    var p = list
    while let i = p {
      if let a = i.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
        let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        if ip == me.sin_addr.s_addr { return String(cString: i.pointee.ifa_name) }
      }
      p = i.pointee.ifa_next
    }
    return nil
  }

  /// Что за интерфейс — по классам его предков в IOKit (запоминается).
  static func kind(of bsd: String) -> String {
    lock.lock(); if let k = kinds[bsd] { lock.unlock(); return k }; lock.unlock()
    var s = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
    var k = "провод"
    for _ in 0..<12 where s != 0 {
      var name = [CChar](repeating: 0, count: 128)
      IOObjectGetClass(s, &name)
      let c = String(cString: name)
      if c.hasPrefix("IOUSBDevice") { k = "USB"; break }
      if c.hasPrefix("IO80211") { k = "Wi‑Fi"; break }
      var parent: io_registry_entry_t = 0
      let r = IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent)
      IOObjectRelease(s)
      s = r == KERN_SUCCESS ? parent : 0
    }
    if s != 0 { IOObjectRelease(s) }
    lock.lock(); kinds[bsd] = k; lock.unlock()
    return k
  }
}

// usb_probe — провод USB до планшета (этап 7.6): режим аксессуара Android (AOA) через IOUSBHost.
//   tools/probe usb_probe -r [serial=R52N30RGCKM] — найти планшет на USB по серийному номеру, спросить версию AOA,
//   переключить в аксессуар, дождаться его. Сам провод в сеансе — mac/engine/UsbLink.swift.
import Foundation
import IOKit
import IOUSBHost

let args = Array(CommandLine.arguments.dropFirst())
func arg(_ n: String) -> String? { args.first { $0.hasPrefix(n + "=") }.map { String($0.dropFirst(n.count + 1)) } }
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

let googleVID = 0x18D1, accessoryPIDs = [0x2D00, 0x2D01]

func find(vendor: Int, products: [Int]? = nil) -> io_service_t? {
  var it: io_iterator_t = 0
  guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return nil }
  defer { IOObjectRelease(it) }
  while case let s = IOIteratorNext(it), s != 0 {
    let v = IORegistryEntryCreateCFProperty(s, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    let p = IORegistryEntryCreateCFProperty(s, "idProduct" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    if v == vendor, products == nil || products!.contains(p ?? -1) { return s }
    IOObjectRelease(s)
  }
  return nil
}
func prop(_ s: io_service_t, _ k: String) -> Any? { IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }

func request(_ d: IOUSBHostObject, type: UInt8, req: UInt8, index: UInt16 = 0, data: NSMutableData? = nil) throws -> Int {
  var r = IOUSBDeviceRequest()
  r.bmRequestType = type; r.bRequest = req; r.wValue = 0; r.wIndex = index; r.wLength = UInt16(data?.length ?? 0)
  var n = 0
  try d.__send(r, data: data, bytesTransferred: &n, completionTimeout: 2)
  return n
}

// 1. уже аксессуар? иначе — найти Android (любой производитель: берём устройство с серийным номером планшета из adb)
var acc = find(vendor: googleVID, products: accessoryPIDs)
if acc == nil {
  let serial = arg("serial") ?? "R52N30RGCKM"
  var it: io_iterator_t = 0
  IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it)
  var dev: io_service_t = 0
  while case let s = IOIteratorNext(it), s != 0 {
    if (prop(s, "kUSBSerialNumberString") as? String) == serial { dev = s; break }
    IOObjectRelease(s)
  }
  IOObjectRelease(it)
  guard dev != 0 else { print("планшета \(serial) на USB нет"); exit(1) }
  print(String(format: "планшет: %04x:%04x, скорость %@", prop(dev, "idVendor") as? Int ?? 0, prop(dev, "idProduct") as? Int ?? 0,
               "\(prop(dev, "Device Speed") ?? "?")"))
  // устройство целиком может держать adb (исключительно) — тогда запросы идут через свободный интерфейс (MTP, № 0):
  // канал управления у устройства один
  let d: IOUSBHostObject
  if let x = try? IOUSBHostDevice(__ioService: dev, options: [], queue: nil, interestHandler: nil) { d = x; print("открыто устройство") }
  else {
    var it2: io_iterator_t = 0
    IORegistryEntryGetChildIterator(dev, kIOServicePlane, &it2)
    var found: IOUSBHostObject?
    while case let c = IOIteratorNext(it2), c != 0 {
      if IOObjectConformsTo(c, "IOUSBHostInterface") != 0, prop(c, "UsbExclusiveOwner") == nil,
         let x = try? IOUSBHostInterface(__ioService: c, options: [], queue: nil, interestHandler: nil) {
        print("устройство занято (\(prop(dev, "UsbExclusiveOwner") ?? "?")) — запросы через интерфейс \(prop(c, "bInterfaceNumber") ?? "?")")
        found = x; break
      }
      IOObjectRelease(c)
    }
    IOObjectRelease(it2)
    guard let x = found else { print("ни устройства, ни свободного интерфейса"); exit(1) }
    d = x
  }
  let v = NSMutableData(length: 2)!
  do { _ = try request(d, type: 0xC0, req: 51, data: v) } catch { print("версия AOA: \(error)"); exit(1) }
  let ver = Int(v.bytes.load(as: UInt16.self))
  print("AOA версии \(ver)")
  let strings = ["Popka", "PopkaDisplay", "Второй экран Mac", "1", "", "popka-1"]
  for (i, s) in strings.enumerated() {
    let b = NSMutableData(data: Data(s.utf8) + Data([0]))
    do { _ = try request(d, type: 0x40, req: 52, index: UInt16(i), data: b) } catch { print("строка \(i): \(error)"); exit(1) }
  }
  let t0 = now()
  do { _ = try request(d, type: 0x40, req: 53) } catch { print("старт: \(error)") }
  d.destroy()
  IOObjectRelease(dev)
  while acc == nil, now() - t0 < 8 { usleep(20_000); acc = find(vendor: googleVID, products: accessoryPIDs) }
  guard acc != nil else { print("аксессуар не появился за 8 с"); exit(1) }
  print(String(format: "аксессуар появился через %.0f мс", (now() - t0) * 1000))
}
let a = acc!
print(String(format: "аксессуар: %04x:%04x, скорость %@", prop(a, "idVendor") as? Int ?? 0, prop(a, "idProduct") as? Int ?? 0,
             "\(prop(a, "Device Speed") ?? "?")"))

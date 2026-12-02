// touch_probe — даст ли macOS обычной программе создать виртуальный сенсорный экран (CoreHID HIDVirtualDevice):
// путь к настоящим касаниям macOS 27 с планшета (docs/RESEARCH.md, «Касания macOS 27»). Касаний не шлёт — только
// создаёт устройство, смотрит, видит ли его система (NSScreen.touchCapabilities, hidutil), и выходит.
//   tools/probe touch_probe -r
// 24.11, macOS 27.2.1: без разрешения com.apple.developer.hid.virtual.device — устройство не создаётся (nil);
// с ним в подписи без профиля от Apple — система не запускает программу («Unsatisfied Entitlements»).
import AppKit
import CoreHID
import Foundation

let desc: [UInt8] = [
  0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01,       // Digitizer / Touch Screen / Application
  0x85, 0x01,                               // отчёт 1
  0x09, 0x22, 0xA1, 0x02,                   // Finger / Logical
  0x09, 0x42, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02,   // Tip Switch
  0x75, 0x07, 0x81, 0x03,                   // добивка
  0x09, 0x51, 0x25, 0x0F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02,             // Contact Identifier
  0x05, 0x01, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x09, 0x30, 0x81, 0x02, 0x09, 0x31, 0x81, 0x02,  // X, Y 0…32767
  0xC0,
  0x05, 0x0D, 0x09, 0x54, 0x25, 0x0A, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, // Contact Count
  0xC0,
]
struct D: HIDVirtualDeviceDelegate {
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?, data: Data) async throws {}
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?, maxSize: Int) async throws -> Data { Data() }
}
let props = HIDVirtualDevice.Properties(descriptor: Data(desc), vendorID: 0x1209, productID: 0x7001, transport: .virtual,
                                        product: "PopkaDisplay touch probe", manufacturer: "PopkaDisplay")
guard let dev = HIDVirtualDevice(properties: props) else {
  print("виртуальное устройство НЕ создано (HIDVirtualDevice вернул nil)")
  exit(1)
}
print("создано: \(dev)")
await dev.activate(delegate: D())
try? await Task.sleep(for: .seconds(2))
for s in NSScreen.screens { print(s.localizedName, "касания:", s.touchCapabilities.contains(.multiTouch) ? "мультитач" : "нет") }
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil"); p.arguments = ["list", "--matching", "{\"ProductID\":0x7001}"]
try? p.run(); p.waitUntilExit()

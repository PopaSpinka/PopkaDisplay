// Заряд планшета (docs/TABLET.md, «Заряд»): открытый вопрос Battery (только заголовок) на порт приёмника и ответ —
// процент, заряжается ли, питание. Без сеанса — строка «Планшет» в панели показывает заряд и когда на планшете часы.
// Открыто: в ответе нет секретов, а сеанс ради него будил бы планшет и держал его Wi‑Fi.
import Foundation
import Network

struct TabletBattery: Equatable {
  var percent: Int
  var state: UInt8     // 0 — не узнать, 1 — разряжается, 2 — заряжается, 3 — полон, 4 — на проводе, не заряжается
  var plugged: UInt8   // питание: 1 — сеть, 2 — USB, 4 — беспроводное, 0 — нет
  var charging: Bool { state == 2 }
  var onPower: Bool { plugged != 0 || state == 2 || state == 3 }

  /// Спросить планшет (Bonjour → адрес, UDP): ответ — или nil через 2 с.
  static func ask(_ t: Discovery.Pi, done: @escaping (TabletBattery?) -> Void) {
    let p = NWParameters.udp
    (p.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
    let c = NWConnection(to: t.endpoint, using: p)
    var finished = false
    func finish(_ b: TabletBattery?) {
      guard !finished else { return }
      finished = true
      c.cancel()
      done(b)
    }
    c.stateUpdateHandler = { st in
      switch st {
      case .ready:
        var q = Data(count: 8)
        q.withUnsafeMutableBytes { r in
          r.storeBytes(of: Proto.magic.littleEndian, as: UInt32.self)
          r[4] = Proto.T.battery.rawValue
        }
        c.send(content: q, completion: .contentProcessed { _ in })
        c.receiveMessage { d, _, _, _ in
          guard let d, d.count >= 12, d.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == Proto.magic.littleEndian,
                d[d.startIndex + 4] == Proto.T.battery.rawValue else { finish(nil); return }
          let pct = Int(d[d.startIndex + 8])
          finish(pct > 100 ? nil : TabletBattery(percent: pct, state: d[d.startIndex + 9], plugged: d[d.startIndex + 10]))
        }
      case .failed, .cancelled: finish(nil)
      default: break
      }
    }
    c.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(nil) }
  }
}

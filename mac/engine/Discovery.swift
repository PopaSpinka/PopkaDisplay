// Поиск приёмников в сети (Bonjour): Pi объявляет _popkadisplay._udp, планшет — _popkatablet._udp (docs/TABLET.md);
// в TXT — версия, отпечаток ключа (id), имя монитора или устройства. Поиск — на один вид (type).
// Адрес — IPv4, как у PiLink. Программе нужно разрешение «Локальная сеть» (NSLocalNetworkUsageDescription,
// NSBonjourServices в Info.plist).
import Foundation
import Network

final class Discovery {
  struct Pi: Equatable, Identifiable {
    let name: String        // имя хоста Pi («raspberrypi»)
    let id: String          // первые 8 байт ключа Pi, hex — по нему узнаём сопряжённого
    let monitor: String
    let endpoint: NWEndpoint
    var paired: Bool { PairedStore.shared.list.contains { $0.key.hasPrefix(id) } }
  }
  var onChange: (([Pi]) -> Void)?
  /// Как шёл поиск — для журнала: смены состояния и первый найденный, со временем от начала (после перезагрузки Mac
  /// первый поиск шёл 20 с, обычно — 4–75 мс; на чём стоит — видно здесь).
  var onLog: ((String) -> Void)?
  private(set) var found: [Pi] = []
  private var browser: NWBrowser?
  private var started = DispatchTime.now(), firstFound = false
  let type: String
  init(type: String = "_popkadisplay._udp") { self.type = type }

  func start() {
    started = DispatchTime.now(); firstFound = false
    let ms = { [unowned self] in Double(DispatchTime.now().uptimeNanoseconds - self.started.uptimeNanoseconds) / 1e6 }
    let b = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .udp)
    b.browseResultsChangedHandler = { [weak self] results, _ in
      if let self, !self.firstFound, !results.isEmpty {
        self.firstFound = true
        self.onLog?(String(format: "поиск %@: первый через %.0f мс", self.type, ms()))
      }
      let list = results.compactMap { r -> Pi? in
        guard case let .service(name, _, _, _) = r.endpoint else { return nil }
        var id = "", monitor = ""
        if case let .bonjour(txt) = r.metadata { id = txt["id"] ?? ""; monitor = txt["monitor"] ?? "" }
        return Pi(name: name, id: id, monitor: monitor, endpoint: r.endpoint)
      }.sorted { $0.name < $1.name }
      self?.found = list
      self?.onChange?(list)
    }
    b.stateUpdateHandler = { [weak self] st in
      self?.onLog?(String(format: "поиск %@: %@ (%.0f мс)", self?.type ?? "", "\(st)", ms()))
      if case .failed = st {   // поиск упал (сеть сменилась) — заново через 2 с
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.stop(); self?.start() }
      }
    }
    b.start(queue: .main)
    browser = b
  }

  func stop() { browser?.cancel(); browser = nil }

  /// Адрес IPv4 найденного Pi (Bonjour → адрес): nil — не вышло за 3 с (тогда в why — на чём застряло).
  static func resolve(_ pi: Pi, done: @escaping (_ addr: String?, _ why: String) -> Void) {
    let p = NWParameters.udp
    (p.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
    let c = NWConnection(to: pi.endpoint, using: p)
    var finished = false, last = "", t0 = DispatchTime.now()
    func finish(_ s: String?) {
      guard !finished else { return }
      finished = true
      c.cancel()
      done(s, String(format: "%@, %.0f мс", last, Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6))
    }
    c.stateUpdateHandler = { st in
      last = "\(st)"
      switch st {
      case .ready:
        if case let .hostPort(host, _) = c.currentPath?.remoteEndpoint ?? c.endpoint {
          var s = "\(host)"
          if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }   // без «%en0»
          finish(s)
        } else { finish(nil) }
      case .failed, .cancelled: finish(nil)
      default: break
      }
    }
    c.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(nil) }
  }
}

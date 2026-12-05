import Foundation
import Network

/// Discovers the existing Android receiver (_popkatablet._udp) and owns one UDP path to it.
/// If Bonjour is blocked (LiveContainer's Info.plist lacks NSBonjourServices) the host can be pointed
/// at the tablet by IP with `connectManual`.
final class PDDiscovery {
    private let queue = DispatchQueue(label: "popkadisplay.discovery")
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var lastEndpoint: NWEndpoint?

    var onDatagram: ((Data) -> Void)?
    var onReady: (() -> Void)?

    /// True once some endpoint (Bonjour or manual) is being used.
    var hasConnection: Bool { queue.sync { connection != nil } }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: "_popkatablet._udp", domain: "local."),
            using: .udp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let services = results.filter {
                if case .service = $0.endpoint { return true }
                return false
            }
            PDStatus.shared.set("bonjour", "found \(services.count) tablet service(s)")
            guard let service = services.first else { return }
            self.connect(to: service.endpoint)
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .setup:
                break
            case .ready:
                PDStatus.shared.set("bonjour", "browsing _popkatablet._udp …")
            case .waiting(let error):
                PDStatus.shared.set("bonjour", "WAITING: \(error) (local network denied, or _popkatablet._udp missing in host NSBonjourServices)")
            case .failed(let error):
                PDStatus.shared.set("bonjour", "FAILED: \(error)")
            case .cancelled:
                PDStatus.shared.set("bonjour", "cancelled")
            @unknown default:
                break
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    /// Talk to the tablet directly by IP address (UDP port 47200).
    func connectManual(ip: String) {
        queue.async { [weak self] in
            guard let self, let port = NWEndpoint.Port(rawValue: PDWire.port) else { return }
            PDStatus.shared.set("udp", "manual target \(ip):\(PDWire.port)")
            self.connect(to: .hostPort(host: NWEndpoint.Host(ip), port: port))
        }
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, let connection = self.connection else { return }
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    PDStatus.shared.set("udp", "send error: \(error)")
                }
            })
        }
    }

    private func connect(to endpoint: NWEndpoint) {
        guard lastEndpoint != endpoint else { return }
        lastEndpoint = endpoint
        connection?.cancel()

        let connection = NWConnection(to: endpoint, using: .udp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                PDStatus.shared.set("udp", "ready → \(endpoint)")
                self.onReady?()
                self.receive(on: connection)
            case .waiting(let error):
                PDStatus.shared.set("udp", "WAITING: \(error)")
            case .failed(let error):
                PDStatus.shared.set("udp", "FAILED: \(error)")
                self.connection = nil
                self.lastEndpoint = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.connection === connection else { return }
            if let data, !data.isEmpty { self.onDatagram?(data) }
            if let error {
                PDStatus.shared.set("udp", "receive error: \(error)")
                return
            }
            self.receive(on: connection)
        }
    }

    func stop() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            self.connection?.cancel()
            self.connection = nil
            self.lastEndpoint = nil
        }
    }
}

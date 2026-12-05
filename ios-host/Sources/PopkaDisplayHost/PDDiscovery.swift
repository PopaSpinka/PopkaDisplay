import Foundation
import Network

/// Discovers the existing Android receiver (_popkatablet._udp) and owns one UDP path to it.
final class PDDiscovery {
    private let queue = DispatchQueue(label: "popkadisplay.discovery")
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var lastEndpoint: NWEndpoint?

    var onDatagram: ((Data) -> Void)?
    var onReady: (() -> Void)?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: "_popkatablet._udp", domain: "local."),
            using: .udp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self,
                  let service = results.first(where: {
                      if case .service = $0.endpoint { return true }
                      return false
                  }) else { return }
            self.connect(to: service.endpoint)
        }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                NSLog("[PopkaDisplayHost] Bonjour browser failed: %@", String(describing: error))
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, let connection = self.connection else { return }
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    NSLog("[PopkaDisplayHost] UDP send: %@", String(describing: error))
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
                self.onReady?()
                self.receive(on: connection)
            case .failed(let error):
                NSLog("[PopkaDisplayHost] receiver connection failed: %@", String(describing: error))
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
                NSLog("[PopkaDisplayHost] UDP receive: %@", String(describing: error))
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

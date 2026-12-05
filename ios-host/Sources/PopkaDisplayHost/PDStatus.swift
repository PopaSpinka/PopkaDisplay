import UIKit

/// Window that never takes touches, so the status overlay does not block the guest app.
final class PDOverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// On-screen diagnostics. Inside a LiveContainer guest NSLog is practically invisible, so every
/// stage of the host (tweak loaded, Bonjour, UDP, Hello/Mode, pairing, capture, frames) writes
/// one line here and the lines are drawn over the guest app.
final class PDStatus {
    static let shared = PDStatus()

    /// Set to false to hide the overlay once everything works.
    var overlayEnabled = true

    private let lock = NSLock()
    private var texts: [String: String] = [:]
    private var order: [String] = []
    private var window: PDOverlayWindow?
    private var label: UILabel?

    func set(_ topic: String, _ text: String) {
        NSLog("[PopkaDisplayHost] %@: %@", topic, text)
        lock.lock()
        if texts[topic] == nil { order.append(topic) }
        texts[topic] = text
        let body = order.map { "\($0): \(texts[$0] ?? "")" }.joined(separator: "\n")
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.render(body) }
    }

    private func render(_ body: String) {
        guard overlayEnabled else { return }
        if window == nil {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
            let overlay: PDOverlayWindow
            if let scene {
                overlay = PDOverlayWindow(windowScene: scene)
            } else {
                overlay = PDOverlayWindow(frame: UIScreen.main.bounds)
            }
            overlay.windowLevel = UIWindow.Level.alert + 100
            overlay.backgroundColor = .clear
            let controller = UIViewController()
            controller.view.backgroundColor = .clear
            controller.view.isUserInteractionEnabled = false
            overlay.rootViewController = controller

            let text = UILabel()
            text.numberOfLines = 0
            text.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .regular)
            text.textColor = .white
            text.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            text.isUserInteractionEnabled = false
            controller.view.addSubview(text)

            overlay.isHidden = false
            window = overlay
            label = text
        }
        guard let window, let label else { return }
        label.text = body
        let top = window.safeAreaInsets.top + 4
        let width = max(100, window.bounds.width - 16)
        let size = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        label.frame = CGRect(x: 8, y: top, width: width, height: size.height)
    }
}

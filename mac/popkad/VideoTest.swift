// Видео на весь второй экран — как фильм в плеере: AVPlayer показывает кадры с частотой ролика (24 / 30 / 60 к/с),
// macOS раскладывает их по тактам дисплея 74,96 Гц. По ролику по кругу, пока идёт прогон.
//   popkad test=video video=build/video/test24.mp4
import AVFoundation
import AppKit

final class VideoTest {
  private let window: NSWindow
  private let player = AVQueuePlayer()
  private var looper: AVPlayerLooper?

  init?(displayID: CGDirectDisplayID, url: URL) {
    guard let screen = NSScreen.screens.first(where: {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
    }) else { return nil }
    window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    window.setFrame(screen.frame, display: true)
    let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    view.wantsLayer = true
    view.layer?.backgroundColor = .black
    let layer = AVPlayerLayer(player: player)
    layer.frame = view.bounds
    layer.videoGravity = .resizeAspect
    view.layer?.addSublayer(layer)
    window.contentView = view
    window.isOpaque = true
    window.orderFrontRegardless()
    looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
    player.isMuted = true
    player.play()
  }
}

// settings_shot — снимки окна настроек по разделам, в светлой и тёмной теме, без сети: та же SettingsView в сцене
// Settings, модель с выставленными состояниями (как panel_shot). Окно появляется на миг и уходит за край экрана;
// снимает его screencapture -l — вместе со стеклом, которое дорисовывает WindowServer.
//   swiftc -O -swift-version 5 -D PHONE -parse-as-library -import-objc-header mac/VirtualDisplay.h -o build/settings_shot \
//     mac/probes/settings_shot.swift mac/engine/*.swift $(ls mac/app/*.swift | grep -v App.swift) mac/popkad/TestPattern.swift
//   build/settings_shot папка   → папка/settings-<раздел>-<светлая|тёмная>.png
import AppKit
import SwiftUI

@main
struct SettingsShot: App {
  @NSApplicationDelegateAdaptor(Shooter.self) private var shooter
  var body: some Scene { Settings { SettingsView().environmentObject(Shooter.model) } }
}

@MainActor
final class Shooter: NSObject, NSApplicationDelegate {
  static let model: AppModel = {
    let m = AppModel()
    let lg = PiMode(width: 2560, height: 1440, refreshHz: 74.96, mmW: 697, mmH: 392, name: "LG HDR QHD")
    m.monitorOn = true; m.power = true; m.state = .running(lg); m.mode = lg; m.brightness = 70
    m.idle.dim = true; m.idle.percent = 20
    m.tabletMode = PiMode(width: 2560, height: 1600, refreshHz: 60, mmW: 227, mmH: 142, name: "Galaxy Tab S5e")
    return m
  }()

  func applicationDidFinishLaunching(_ n: Notification) {
    NSApp.setActivationPolicy(.accessory)
    let dir = CommandLine.arguments.dropFirst().first ?? "."
    Task { @MainActor in
      openSettings()
      try? await Task.sleep(nanoseconds: 800_000_000)
      guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { print("окно настроек не открылось"); exit(1) }
      w.setFrameOrigin(NSPoint(x: -4000, y: -4000))
      for (theme, look) in [("светлая", NSAppearance.Name.aqua), ("тёмная", .darkAqua)] {
        NSApp.appearance = NSAppearance(named: look)
        for s in SettingsSection.allCases {
          SettingsNav.shared.section = s
          try? await Task.sleep(nanoseconds: 700_000_000)
          shot(w, "\(dir)/settings-\(s.rawValue)-\(theme).png")
        }
      }
      NSApp.terminate(nil)
    }
  }

  /// «Настройки…» из меню программы — showSettingsWindow: в SwiftUI-программах больше не работает.
  private func openSettings() {
    for top in NSApp.mainMenu?.items ?? [] {
      for item in top.submenu?.items ?? [] where item.keyEquivalent == "," {
        if let a = item.action { NSApp.sendAction(a, to: item.target, from: item); return }
      }
    }
    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
  }

  private func shot(_ w: NSWindow, _ path: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-o", "-x", "-l\(w.windowNumber)", path]
    try? p.run()
    p.waitUntilExit()
    print(path, Int(w.frame.width), "×", Int(w.frame.height))
  }
}

// PopkaDisplay — программа в строке меню: второй монитор Mac на мониторе Raspberry Pi (вариант Б с холста дизайна).
import AppKit
import SwiftUI

@main
struct PopkaDisplayApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var model = AppModel.shared

  var body: some Scene {
    MenuBarExtra {
      PanelView().environmentObject(model)
    } label: {
      MenuLabel().environmentObject(model)
    }
    .menuBarExtraStyle(.window)
    Settings { SettingsView().environmentObject(model) }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ n: Notification) {
    MainActor.assumeIsolated { AppModel.shared.boot() }
  }
  /// Выход — сначала закрыть все сеансы, и «только мышь», и видео на планшет: Pi и планшет узнают (Bye), AWDL вернётся
  /// (было 25.11: выход из Finder или AppleScript при выключенном экране оставлял AWDL выключенным — сеанс мыши его
  /// держал, а закрывались только сеансы с картинкой; AirDrop не работал), дисплеи уйдут. Не успели за 4 с — всё равно.
  func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
    MainActor.assumeIsolated {
      var replied = false
      let reply = { if !replied { replied = true; app.reply(toApplicationShouldTerminate: true) } }
      AppModel.shared.closeSessions { reply() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) { reply() }
      return .terminateLater
    }
  }
}

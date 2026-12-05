// Первый запуск: четыре шага — «Запись экрана», AWDL, найти Малинку, сопрячь (холст дизайна, «Первый запуск»).
import AppKit
import CoreGraphics
import SwiftUI

/// Состояние шагов (без @State: макросы SwiftUI есть только в Xcode, а собираем без него).
final class WelcomeState: ObservableObject {
  @Published var screenOK = CGPreflightScreenCaptureAccess()
  @Published var awdlSkipped = false
}

struct WelcomeView: View {
  @EnvironmentObject var m: AppModel
  @StateObject private var st = WelcomeState()
  private var screenOK: Bool { st.screenOK }
  private var awdlOK: Bool { m.awdlRule || st.awdlSkipped }
  private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

  var body: some View {
    HStack(spacing: 0) {
      VStack(spacing: 18) {
        AppGlyph(size: 84)
        Text("PopkaDisplay").font(.system(size: 18, weight: .bold))
        Text(L("A Raspberry Pi monitor —\na second screen for this Mac", "Монитор Малинки —\nвторой экран этого Mac")).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
      .frame(width: 220).frame(maxHeight: .infinity).background(Color(red: 0.11, green: 0.14, blue: 0.21))

      VStack(alignment: .leading, spacing: 16) {
        Text(L("Four steps and you're done", "Четыре шага — и готово")).font(.system(size: 20, weight: .bold))
        step(1, screenOK, L("Allow Screen Recording", "Разрешить «Запись экрана»"),
             L("This lets the app see the second monitor's picture.", "Так программа видит картинку второго монитора.")) {
          if !screenOK { Button(L("Allow…", "Разрешить…")) { m.requestScreenCapturePermission() } }
        }
        step(2, awdlOK, L("Allow turning off AWDL", "Разрешить выключать AWDL"),
             L("Otherwise the Mac's Wi‑Fi leaves its channel for 90 ms every half second. One command in Terminal; you type the password, once.",
               "Иначе Wi‑Fi Mac каждые полсекунды уходит с канала на 90 мс. Одна команда в Терминале, пароль вводите вы — один раз.")) {
          if !awdlOK {
            HStack {
              Button(L("Copy Command", "Скопировать команду")) {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(AwdlGuard.ruleCommand, forType: .string)
              }
              Button(L("Skip", "Пропустить")) { m.awdlOff = false; st.awdlSkipped = true }
            }
          }
        }
        step(3, !m.found.isEmpty, L("Find the Raspberry Pi", "Найти Малинку"),
             m.found.first.map { L("\($0.name) is online · monitor \($0.monitor)", "\($0.name) в сети · монитор \($0.monitor)") }
               ?? L("Searching the network…", "Ищу в сети…")) { EmptyView() }
        step(4, m.chosenPi?.paired ?? false, L("Pair the Mac and the Raspberry Pi", "Сопрячь Mac и Малинку"),
             L("Enter the code from the monitor — and the picture is encrypted.", "Код с экрана монитора — и картинка шифруется.")) { EmptyView() }
        Spacer()
        HStack {
          Spacer()
          Button(L("Later", "Позже")) { done() }
          Button(m.chosenPi?.paired == true ? L("Done", "Готово") : L("Pair…", "Сопрячь…")) { done(); m.setMonitor(true) }
            .buttonStyle(.borderedProminent).disabled(m.found.isEmpty)
        }
      }
      .padding(26)
    }
    .frame(width: 720, height: 500)
    .onReceive(tick) { _ in
      st.screenOK = CGPreflightScreenCaptureAccess()
      if !awdlOK { m.checkAwdlRule() }
    }
  }

  private func done() {
    UserDefaults.standard.set(true, forKey: "welcomed")
    m.closeWindow("welcome")
  }

  private func step<A: View>(_ n: Int, _ ok: Bool, _ title: String, _ text: String, @ViewBuilder action: () -> A) -> some View {
    HStack(alignment: .top, spacing: 12) {
      ZStack {
        Circle().fill(ok ? Color.green : Color.clear).overlay(Circle().stroke(ok ? Color.green : Color.accentColor, lineWidth: 2))
        if ok { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.black) }
        else { Text("\(n)").font(.system(size: 12, weight: .bold)).foregroundStyle(.tint) }
      }
      .frame(width: 24, height: 24)
      VStack(alignment: .leading, spacing: 6) {
        Text(title).fontWeight(.semibold)
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        action()
      }
    }
  }
}

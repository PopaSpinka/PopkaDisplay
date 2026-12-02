// Ввод кода сопряжения: код показан на мониторе Pi или на экране планшета (холст дизайна, «Сопряжение Mac и Малинки»).
import SwiftUI

/// Набираемый код (без @State: макросы SwiftUI есть только в Xcode).
final class CodeField: ObservableObject { @Published var text = "" }

struct PairView: View {
  @EnvironmentObject var m: AppModel
  @StateObject private var field = CodeField()

  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "lock.display").font(.system(size: 38)).foregroundStyle(.tint)
      Text(L("Pairing with \(m.pairingName)", "Сопряжение с \(m.pairingName)")).font(.system(size: 15, weight: .bold))
      content
    }
    .padding(24)
    .frame(width: 360)
  }

  @ViewBuilder private var content: some View {
    switch m.pairingState {
    case .pairing(.failed(let why)):
      Text(why).font(.system(size: 12)).foregroundStyle(.orange).multilineTextAlignment(.center)
      HStack {
        Button(L("Close", "Закрыть")) { m.cancelPairing() }
        Button(L("Try Again", "Ещё раз")) { if m.pairingTablet { m.pairTablet() } else { m.pair() } }.buttonStyle(.borderedProminent)
      }
    case .pairing(.waiting):
      ProgressView().controlSize(.small)
      Text(m.pairingTablet ? L("Waiting for the tablet…", "Жду планшет…") : L("Waiting for the Raspberry Pi…", "Жду Малинку…")).font(.system(size: 12)).foregroundStyle(.secondary)
    default:
      Text(m.pairingTablet ? L("Enter the code shown on the tablet's screen now", "Введите код, который сейчас показан на экране планшета")
                           : L("Enter the code shown on the Raspberry Pi's monitor now", "Введите код, который сейчас показан на мониторе Малинки"))
        .font(.system(size: 12)).foregroundStyle(.secondary)
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)   // длинная — в две строки, не «…»
      TextField("000 000", text: $field.text)
        .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
        .multilineTextAlignment(.center)
        .textFieldStyle(.roundedBorder)
        .frame(width: 200)
        .onChange(of: field.text) { _, v in
          let d = String(v.filter(\.isNumber).prefix(6))
          let shown = d.count > 3 ? String(d.prefix(3)) + " " + String(d.dropFirst(3)) : d
          if shown != v { field.text = shown }
        }
        .onSubmit(submit)
      if m.pairWrong { Text(L("The code didn't match — check the digits", "Код не совпал — проверьте цифры")).font(.system(size: 12)).foregroundStyle(.orange) }
      HStack {
        Button(L("Cancel", "Отмена")) { m.cancelPairing() }.keyboardShortcut(.cancelAction)
        Button(L("Pair", "Сопрячь"), action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
          .disabled(field.text.filter(\.isNumber).count != 6)
      }
      Text(m.pairingTablet ? L("The code makes sure the Mac talks to this very tablet, not to someone in the middle.",
                               "Код — чтобы убедиться, что Mac говорит именно с этим планшетом, а не с кем-то посередине.")
                           : L("The code makes sure the Mac talks to this very Raspberry Pi, not to someone in the middle.",
                               "Код — чтобы убедиться, что Mac говорит именно с этой Малинкой, а не с кем-то посередине."))
        .font(.system(size: 11)).foregroundStyle(.tertiary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func submit() {
    guard field.text.filter(\.isNumber).count == 6 else { return }
    m.pairWrong = false
    m.submitCode(field.text)
    field.text = ""
  }
}

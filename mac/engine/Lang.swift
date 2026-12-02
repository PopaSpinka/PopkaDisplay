// Язык надписей программы: английский (по умолчанию) или русский — Настройки → Основные → «Language / Язык»
// (UserDefaults, ключ language: "en" | "ru"). Каждая надпись — парой прямо на месте: L("Monitor", "Монитор").
// Журнал программы (AppLog) и сообщения popkad — по-русски, как были.
import Foundation

enum Lang: String, CaseIterable, Identifiable {
  case en, ru
  var id: String { rawValue }
  /// Название языка — на нём самом.
  var title: String { self == .en ? "English" : "Русский" }
  static let key = "language"
  static var current: Lang { Lang(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .en }
}

/// Надпись на выбранном языке.
func L(_ en: String, _ ru: String) -> String { Lang.current == .ru ? ru : en }

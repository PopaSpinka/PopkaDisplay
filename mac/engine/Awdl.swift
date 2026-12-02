// AWDL — радио AirDrop/Handoff/Universal Control: раз в 0,52 с уводит Wi-Fi Mac с канала на ~90 мс
// (docs/RESEARCH.md, «Сеть»). Пока работает экран — выключен; macOS включила сама — снова выключить;
// на выходе — вернуть, как было. Права — правило sudo без пароля ровно на две команды (ставит пользователь).
// Что AWDL выключили мы, помнит файл-метка: если программу убили посреди сеанса, следующий запуск вернёт AWDL.
import Darwin
import Foundation

final class AwdlGuard {
  /// Один на программу: сеансов бывает два (Pi и планшет) — AWDL выключен, пока идёт хоть один, и возвращается, когда
  /// кончился последний. Со своим стражем у каждого второй сеанс увидел бы AWDL выключенным первым и, закончившись,
  /// оставил бы его выключенным навсегда, а первый вернул бы его посреди второго.
  static let shared = AwdlGuard()
  private var users = 0
  private let usersLock = NSLock()
  func acquire() { usersLock.lock(); users += 1; let first = users == 1; usersLock.unlock(); if first { start() } }
  func release() { usersLock.lock(); users = max(0, users - 1); let last = users == 0; usersLock.unlock(); if last { stop() } }

  private var wasUp = false
  private var timer: DispatchSourceTimer?
  private var reenabled = 0, lastReenable: UInt64 = 0
  /// Куда писать события (программа — в свой журнал; popkad — в терминал).
  static var log: (String) -> Void = { print($0) }
  private(set) var available = true
  /// Метка «AWDL выключили мы»: есть, пока выключен нами.
  private static let mark = PDCrypto.dir.appendingPathComponent("awdl-down")
  private static var marked: Bool { FileManager.default.fileExists(atPath: mark.path) }
  private static func setMark(_ on: Bool) {
    if on { FileManager.default.createFile(atPath: mark.path, contents: nil) } else { try? FileManager.default.removeItem(at: mark) }
  }

  /// После аварийного выхода: AWDL выключили мы и не вернули — вернуть (вызывать, когда сеанса нет).
  static func restoreIfLeftDown() {
    guard marked else { return }
    if isUp() || set(true) { setMark(false) }
  }

  /// Команда для Терминала: разрешение sudo без пароля ровно на две команды (ставит пользователь, один раз).
  static let ruleCommand = "echo \"$(whoami) ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up\" | sudo tee /etc/sudoers.d/popkadisplay-awdl && sudo chmod 440 /etc/sudoers.d/popkadisplay-awdl"

  /// Есть ли право выключать AWDL без пароля.
  static func allowed() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "-l", "/sbin/ifconfig", "awdl0", "down"]
    p.standardError = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
  }

  static func isUp() -> Bool {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return false }
    defer { freeifaddrs(list) }
    var p = list
    while let a = p {
      if String(cString: a.pointee.ifa_name) == "awdl0" { return (a.pointee.ifa_flags & UInt32(IFF_UP)) != 0 }
      p = a.pointee.ifa_next
    }
    return false
  }

  @discardableResult static func set(_ up: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "/sbin/ifconfig", "awdl0", up ? "up" : "down"]
    p.standardError = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
  }

  private func start() {
    reenabled = 0; lastReenable = 0
    wasUp = AwdlGuard.isUp() || AwdlGuard.marked   // метка — выключен нами в прошлый раз и не возвращён
    if wasUp && AwdlGuard.isUp() && !AwdlGuard.set(false) {
      available = false
      AwdlGuard.log("AWDL: нет права выключать (правило sudo) — работаю с ним, по Wi-Fi будут провалы")
      return
    }
    if wasUp { AwdlGuard.setMark(true) }
    // macOS включила сама (AirDrop, Handoff, Universal Control) — снова выключить. Проверка раз в 0,25 с (getifaddrs —
    // микросекунды): включённый AWDL каждые 0,52 с уводит Wi-Fi с канала на ~90 мс — рывки картинки через равные
    // промежутки; было раз в 2 с — до 2 с рывков. Каждый раз — в журнал, со временем от прошлого.
    let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    t.schedule(deadline: .now() + 0.25, repeating: 0.25)
    t.setEventHandler { [weak self] in
      guard let self, AwdlGuard.isUp() else { return }
      let now = nowNs()
      self.reenabled += 1
      let since = self.lastReenable == 0 ? "" : String(format: " (через %.0f с после прошлого раза)", Double(now - self.lastReenable) / 1e9)
      self.lastReenable = now
      AwdlGuard.log("AWDL: macOS включила снова — выключаю, \(self.reenabled)-й раз за сеанс\(since)")
      AwdlGuard.set(false)
    }
    t.resume()
    timer = t
  }

  private func stop() {
    timer?.cancel()
    timer = nil
    if wasUp && available && AwdlGuard.set(true) { AwdlGuard.setMark(false) }
  }
}

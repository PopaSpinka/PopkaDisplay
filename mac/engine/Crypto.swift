// Шифрование PopkaDisplay на Mac (CryptoKit): ключи Mac, сопряжённые Pi и планшеты, ключи сеанса и сопряжения,
// AES-256-GCM для каждого пакета с защитой от повторов. Те же формулы, что на Pi (pi/rx/crypto.cpp) и на планшете
// (android/…/Keys.java) — docs/PROTOCOL.md, «Шифрование».
import CryptoKit
import Foundation

enum PDCrypto {
  /// ~/Library/Application Support/PopkaDisplay — ключ Mac и список сопряжённых Pi (только для этого пользователя).
  static let dir: URL = {
    let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PopkaDisplay")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return d
  }()

  /// Ключ Mac — один на всю жизнь на каждый вид ключей: создаётся при первом запуске, файл только для владельца.
  /// X25519 — identity (Pi), P-256 — identity-p256 (планшет).
  static func identity(_ curve: Curve) -> AgreementKey { curve == .x25519 ? idX : idP }
  private static let idX = loadIdentity(.x25519, "identity")
  private static let idP = loadIdentity(.p256, "identity-p256")
  private static func loadIdentity(_ c: Curve, _ file: String) -> AgreementKey {
    let url = dir.appendingPathComponent(file)
    if let d = try? Data(contentsOf: url), let k = AgreementKey(c, raw: d) { return k }
    let k = AgreementKey(c)
    FileManager.default.createFile(atPath: url.path, contents: k.raw, attributes: [.posixPermissions: 0o600])
    return k
  }

  static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }
  static func hmac(_ key: Data, _ msg: String) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
  }
  static func hkdf(_ ikm: Data, salt: Data, info: String, count: Int) -> Data {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(info.utf8), outputByteCount: count)
      .withUnsafeBytes { Data($0) }
  }
  static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
}

/// Вид ключей приёмника. Pi — X25519 (протокол 2); планшет Android — P-256 (протокол 3): X25519 в Android 10 нет
/// (docs/RESEARCH.md, «Планшет»). Формулы те же, ключи — 65 байт (X9.63: 04 ‖ X ‖ Y), метки свои — ключи одного вида
/// никогда не совпадут с ключами другого.
enum Curve: String, Codable {
  case x25519, p256
  var keyLen: Int { self == .x25519 ? 32 : 65 }
  var version: UInt32 { self == .x25519 ? 2 : 3 }
  /// «PopkaDisplay session v1» у X25519, «PopkaDisplay p256 session v1» у P-256.
  func label(_ what: String) -> String { self == .x25519 ? "PopkaDisplay \(what) v1" : "PopkaDisplay p256 \(what) v1" }
}

/// Закрытый ключ согласования (постоянный или разовый) любого вида.
struct AgreementKey {
  let curve: Curve
  private let x: Curve25519.KeyAgreement.PrivateKey?
  private let p: P256.KeyAgreement.PrivateKey?

  init(_ c: Curve) {
    curve = c
    x = c == .x25519 ? Curve25519.KeyAgreement.PrivateKey() : nil
    p = c == .p256 ? P256.KeyAgreement.PrivateKey() : nil
  }
  init?(_ c: Curve, raw: Data) {
    curve = c
    switch c {
    case .x25519: guard raw.count == 32, let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) else { return nil }; x = k; p = nil
    case .p256: guard let k = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) else { return nil }; x = nil; p = k
    }
  }
  /// Закрытый — для файла.
  var raw: Data { x?.rawRepresentation ?? p!.rawRepresentation }
  /// Открытый — в сеть: X25519 — 32 байта, P-256 — 65 (X9.63).
  var publicKey: Data { x?.publicKey.rawRepresentation ?? p!.publicKey.x963Representation }

  /// Общий секрет с чужим открытым ключом (32 байта; у P-256 — координата X). nil — ключ не годится.
  func dh(_ pub: Data) -> Data? {
    if let x {
      guard let k = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub),
            let s = try? x.sharedSecretFromKeyAgreement(with: k) else { return nil }
      return s.withUnsafeBytes { Data($0) }
    }
    guard pub.count == 65, let k = try? P256.KeyAgreement.PublicKey(x963Representation: pub),
          let s = try? p!.sharedSecretFromKeyAgreement(with: k) else { return nil }
    return s.withUnsafeBytes { Data($0) }
  }
}

/// Сопряжённые Pi: paired.json — ключ (hex), имя, монитор, последний адрес.
final class PairedStore: @unchecked Sendable {
  struct Pi: Codable, Equatable { var key: String; var name: String; var monitor: String; var host: String }
  static let shared = PairedStore()
  private let url = PDCrypto.dir.appendingPathComponent("paired.json")
  private let lock = NSLock()
  private(set) var list: [Pi] = []

  init() {
    if let d = try? Data(contentsOf: url), let l = try? JSONDecoder().decode([Pi].self, from: d) { list = l }
  }
  func find(_ key: Data) -> Pi? { lock.lock(); defer { lock.unlock() }; return list.first { $0.key == PDCrypto.hex(key) } }
  func add(_ p: Pi) {
    lock.lock()
    list.removeAll { $0.key == p.key }
    list.append(p)
    let l = list
    lock.unlock()
    if let d = try? JSONEncoder().encode(l) {
      FileManager.default.createFile(atPath: url.path, contents: d, attributes: [.posixPermissions: 0o600])
    }
  }
  func remove(_ key: String) {
    lock.lock(); list.removeAll { $0.key == key }; let l = list; lock.unlock()
    if let d = try? JSONEncoder().encode(l) { try? d.write(to: url) }
  }
}

/// AES-256-GCM в одну сторону: nonce = направление (u32) + номер пакета (u64), little-endian; приём — с окном от повторов.
final class Aead: @unchecked Sendable {
  private let key: SymmetricKey
  private let dir: UInt32
  private var top: UInt64 = 0
  private var window = [UInt64](repeating: 0, count: 16)   // последние 1024 номера

  init(key: Data, dir: UInt32) { self.key = SymmetricKey(data: key); self.dir = dir }

  private func nonce(_ c: UInt64) -> AES.GCM.Nonce {
    var n = Data(count: 12)
    n.withUnsafeMutableBytes { p in
      p.storeBytes(of: dir.littleEndian, toByteOffset: 0, as: UInt32.self)
      p.storeBytes(of: c.littleEndian, toByteOffset: 4, as: UInt64.self)
    }
    return try! AES.GCM.Nonce(data: n)
  }

  /// шифр || метка (16 байт)
  func seal(_ counter: UInt64, aad: UnsafeRawBufferPointer, plain: UnsafeRawBufferPointer) -> Data {
    let box = try! AES.GCM.seal(plain, using: key, nonce: nonce(counter), authenticating: aad)
    return box.ciphertext + box.tag
  }

  /// nil — подделка, чужой ключ или повтор
  func open(_ counter: UInt64, aad: Data, sealed: Data) -> Data? {
    guard sealed.count >= 16, counter > 0 else { return nil }
    if counter <= top && (top - counter >= 1024 || window[Int((counter % 1024) / 64)] & (1 << (counter % 64)) != 0) { return nil }
    guard let box = try? AES.GCM.SealedBox(nonce: nonce(counter), ciphertext: sealed.prefix(sealed.count - 16), tag: sealed.suffix(16)),
          let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
    if counter > top {
      if counter - top >= 1024 { window = [UInt64](repeating: 0, count: 16) }
      else { var c = top + 1; while c < counter { window[Int((c % 1024) / 64)] &= ~(1 << (c % 64)); c += 1 } }
      top = counter
    }
    window[Int((counter % 1024) / 64)] |= 1 << (counter % 64)
    return plain
  }
}

// Протокол PopkaDisplay — зеркало pi/rx/proto.h (описание — docs/PROTOCOL.md).
import Foundation

enum Proto {
  static let magic: UInt32 = 0x5344_4B50   // "PKDS"
  static let port: UInt16 = 47200
  static let payload = 1200
  static let videoHeader = 28
  static let wallHeader = 20   // заголовок, номер обоев, кусок, кусков, размер
  enum T: UInt8 {
    case video = 1, hello, mode, ping, pong, recover, report, bye, nack, cursor, shape, shapeNeed, cursorShown
    case pairStart, pairCommit, pairKey, pairReveal, pairConfirm, pairDone, pairAbort
    case brightness   // яркость монитора, % (DDC/CI на Pi)
    case mouse        // мышь, подключённая к Pi
    case keys         // клавиатура, подключённая к Pi
    case inputDevs    // что подключено к Pi: мышь, клавиатуры
    case wall         // обои экрана Малинки — кусок опорного кадра HEVC (Mac → Pi)
    case wallAck      // обои: каких кусков нет (пусто — всё есть, записаны) (Pi → Mac)
    case idle         // что делать с монитором без трансляции (Mac → Pi)
    case touch        // касание планшета — готовый жест мыши (планшет → Mac, TabletTouch)
    case device       // серийный номер планшета — по нему провод USB только с ним (планшет → Mac)
    case audio        // звук монитора — кусок PCM 24 бита (Mac → Pi, docs/AUDIO.md)
    case audioNack    // каких кусков звука нет (Pi → Mac)
    case audioStat    // запас звука на Pi — для подстройки часов (Pi → Mac)
    case view         // как повёрнут монитор Pi: 0, 90, 180, 270° по часовой (Mac → Pi, docs/ROTATION.md)
    case movieOpen    // видео на экран: адрес и линия времени (Mac → экран, docs/VIDEO.md)
    case movieTime    // видео: новая линия времени (Mac → экран)
    case movieStop    // видео: убрать (Mac → экран)
    case movieState   // видео: что с ним на экране (экран → Mac)
    // номер — явно: и без телефонных номеров выше дальше — те же, что в pi/rx/proto.h
    case switchKeys = 41   // F2 и замочек клавиатуры Pi (и F1 — телефон) переключают монитор: крышка закрыта (Mac → Pi)
    case macWant      // нажали F2: «стол Mac — на монитор»; замочек: «запри Mac, монитор — на заставку» (Pi → Mac)
    case battery      // заряд планшета: открытый вопрос и ответ, и без сеанса (Mac ↔ планшет, docs/TABLET.md, «Заряд»)
    case powerOff     // выключись: Pi завершает систему — потом её можно выдернуть из розетки (Mac → Pi)
  }
  static let flagKey: UInt8 = 1       // опорный
  static let flagRefresh: UInt8 = 2   // распаковывается и после потери: опорный или от подтверждённого LTR
  static let flagRetx: UInt8 = 4      // дослан по NACK
}

enum PiStatus: UInt8 {
  case shown = 1, replaced, lost, waitRecover, decodeError, commitFail
  var name: String {
    switch self {
    case .shown: return "показан"
    case .replaced: return "заменён свежим"
    case .lost: return "потерян"
    case .waitRecover: return "ждал восстановления"
    case .decodeError: return "ошибка распаковки"
    case .commitFail: return "экран не принял"
    }
  }
}

struct PiMode: Equatable, Codable {
  var width = 0, height = 0
  var refreshHz = 0.0
  var mmW = 0, mmH = 0
  var name = ""
}

struct PiReport {
  var frame: UInt32
  var status: PiStatus
  var first, complete, decoded, commit, shown: UInt64   // часы Pi, нс
}

/// Монитор Малинки без трансляции (Настройки → Монитор): приглушить до percent % или выключить — через delay секунд
/// после того, как картинка ушла (-1 — никогда). Помнит и делает Pi (docs/PI.md, «Без трансляции»).
struct PiIdle: Codable, Equatable {
  var dim = false
  var delay = 600
  var percent = 10
  /// Ступени ползунка «Через».
  static let delays = [0, 5, 30, 60, 300, 600, 1800, 3600, -1]
  static func title(_ d: Int) -> String {
    switch d {
    case ..<0: return L("never", "никогда")
    case 0: return L("right away", "сразу")
    case ..<60: return L("\(d) s", "\(d) с")
    case ..<3600: return L("\(d / 60) min", "\(d / 60) мин")
    default: return L("\(d / 3600) h", "\(d / 3600) ч")
    }
  }
}

struct Bytes {
  var b: [UInt8] = []
  mutating func u8(_ v: UInt8) { b.append(v) }
  mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
  mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
  mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
}

extension UnsafeRawBufferPointer {
  func u16(_ o: Int) -> UInt16 { UInt16(littleEndian: loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
  func u32(_ o: Int) -> UInt32 { UInt32(littleEndian: loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
  func u64(_ o: Int) -> UInt64 { UInt64(littleEndian: loadUnaligned(fromByteOffset: o, as: UInt64.self)) }
}

// Выход звука macOS (Core Audio): какое устройство выбрано, выбрать другое, следить за сменой выбора и списка
// устройств — для «Звук на монитор» (docs/AUDIO.md): включили — выход macOS становится устройством PopkaDisplay,
// выключили — прежним.
import CoreAudio
import Foundation

enum SystemAudio {
  static let popkaUID = "com.popka.display.audio"

  private static func address(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  }

  /// Устройство по UID (nil — его сейчас нет).
  static func device(uid: String) -> AudioDeviceID? {
    var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var cf = uid as CFString
    let st = withUnsafePointer(to: &cf) { q in
      AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), q, &size, &id)
    }
    return st == 0 && id != kAudioObjectUnknown ? id : nil
  }

  static func uid(of id: AudioDeviceID) -> String? {
    var a = address(kAudioDevicePropertyDeviceUID)
    var uid: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &uid) == 0, let u = uid else { return nil }
    return u.takeRetainedValue() as String
  }

  static var defaultOutput: AudioDeviceID {
    var a = address(kAudioHardwarePropertyDefaultOutputDevice)
    var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
    return id
  }

  @discardableResult static func setDefaultOutput(_ id: AudioDeviceID) -> Bool {
    var a = address(kAudioHardwarePropertyDefaultOutputDevice)
    var d = id
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &d) == 0
  }

  /// Выбран выход PopkaDisplay?
  static var popkaIsOutput: Bool { device(uid: popkaUID).map { $0 == defaultOutput } ?? false }

  /// Следить: сменился выбранный выход или список устройств (появилось или ушло PopkaDisplay) — на главной очереди.
  static func watch(_ changed: @escaping () -> Void) {
    for s in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
      var a = address(s)
      AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in changed() }
    }
  }
}

// ⌥⌘D — второй монитор вкл/выкл из любой программы (Carbon RegisterEventHotKey: разрешений не нужно).
import Carbon
import Foundation

final class HotKey {
  static let shared = HotKey()
  private var ref: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var action: (() -> Void)?

  func register(_ action: @escaping () -> Void) {
    self.action = action
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, _, data in
      guard let data else { return noErr }
      Unmanaged<HotKey>.fromOpaque(data).takeUnretainedValue().action?()
      return noErr
    }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    let id = EventHotKeyID(signature: OSType(0x504B_4453), id: 1)   // «PKDS»
    RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &ref)
  }
}

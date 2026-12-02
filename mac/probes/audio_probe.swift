// audio_probe — проверки звукового устройства PopkaDisplay (docs/AUDIO.md), не трогая выбранный выход macOS.
//   tools/probe audio_probe -r [sec=2] [hz=440] [clicks] [buf=512] — играть тон (или щелчки раз в секунду — для замера
//   задержки) прямо в устройство «PopkaDisplay» (AudioUnit вывода с выбранным устройством); buf — порция службы звука,
//   кадров (Музыка и браузеры просят до 4096 — звук приходит пачками)
import AudioToolbox
import CoreAudio
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
func arg(_ n: String) -> String? { args.first { $0.hasPrefix(n + "=") }.map { String($0.dropFirst(n.count + 1)) } }
let seconds = Double(arg("sec") ?? "2") ?? 2, hz = Double(arg("hz") ?? "440") ?? 440, clicks = args.contains("clicks")
let bufFrames = UInt32(arg("buf") ?? "") ?? 0

func device(uid: String) -> AudioDeviceID? {
  var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
  var cf = uid as CFString
  let st = withUnsafePointer(to: &cf) { q in
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), q, &size, &id)
  }
  return st == 0 && id != 0 ? id : nil
}

guard let dev = device(uid: "com.popka.display.audio") else { print("устройства PopkaDisplay нет"); exit(1) }
var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                     componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
var unit: AudioUnit?
AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &unit)
let u = unit!
var d = dev
if bufFrames > 0 {
  var sz = bufFrames
  AudioUnitSetProperty(u, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &sz, 4)
}
AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, UInt32(MemoryLayout<AudioDeviceID>.size))
var fmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                      mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
                                      mBitsPerChannel: 32, mReserved: 0)
AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))

final class Gen { var n = 0 }
let gen = Gen()
var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, io in
  let g = Unmanaged<Gen>.fromOpaque(ref).takeUnretainedValue()
  let buf = UnsafeMutableAudioBufferListPointer(io!)[0]
  let p = buf.mData!.assumingMemoryBound(to: Float.self)
  for i in 0..<Int(frames) {
    let t = g.n + i
    var v: Float
    if clicks { v = t % 48000 < 48 ? 0.5 : 0 }   // щелчок 1 мс раз в секунду
    else { v = 0.25 * Float(sin(2 * Double.pi * hz * Double(t) / 48000)) }
    p[2 * i] = v; p[2 * i + 1] = v
  }
  g.n += Int(frames)
  return noErr
}, inputProcRefCon: Unmanaged.passUnretained(gen).toOpaque())
AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
guard AudioUnitInitialize(u) == noErr, AudioOutputUnitStart(u) == noErr else { print("не запустить вывод"); exit(1) }
if bufFrames > 0 {   // порция устройства — после выбора устройства
  var sz = bufFrames
  var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  AudioObjectSetPropertyData(dev, &a, 0, nil, 4, &sz)
  var got = UInt32(0), gs = UInt32(4)
  AudioObjectGetPropertyData(dev, &a, 0, nil, &gs, &got)
  print("порция службы звука: \(got) кадров")
}
print(clicks ? "щелчки в PopkaDisplay, \(seconds) с" : "тон \(hz) Гц в PopkaDisplay, \(seconds) с")
Thread.sleep(forTimeInterval: seconds)
AudioOutputUnitStop(u)
print("отдано кадров: \(gen.n)")

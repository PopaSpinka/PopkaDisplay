// popkad — второй монитор из терминала: проверки и замеры (программа в трее — mac/app).
//   popkad [pi=хост] (без него — первая Малинка, найденная в сети) [retina] [tablet [points=1280]] (приёмник — планшет: pi=адрес планшета, стол в точках) [test|test=text|test=mixed|test=cursor|test=video video=ролик.mp4|test=web mode=scroll|drag|still] [sec=N] [trace=файл.csv] [br=100] [maxqp=22] [rate=400]
//          [videocursor] (курсор — в кадре, как на этапе 1; иначе — отдельным слоем Pi)
//          проверка надёжности: [loss=%] [burst=пакетов] (пачка раз в 3 с) [kill=с] (кадр целиком раз в N с)
//          [stall=мс] [stallevery=с] (раз в 4 с отправка стоит столько мс — как провал эфира Wi-Fi)
//          [mute=мс] (раз в 10 с Mac молчит совсем — как пропал Wi-Fi: плашка «нет связи» на Pi)
//          [brightness=%] — поставить яркость монитора Pi (DDC/CI), в журнале — что ответил монитор
//          [dim=%] [after=с] — без трансляции приглушить до % через с секунд (иначе — выключить через after; -1 — никогда)
//          [quality[=папка]] — мерило чёткости: каждый кадр распаковать на Mac и сравнить с захватом; картинки — в папку
//          [rot=90|180|270] — монитор Pi повёрнут по часовой (дисплей Mac — как висит монитор, docs/ROTATION.md)
//          [iface=en0] — связь только через этот интерфейс (сравнить Wi-Fi с проводом, docs/CABLE.md)
//          [audio=tone|clicks|device] — звук на монитор Pi: тон 440 Гц или щелчок раз в секунду (без звукового
//          устройства); device — от звукового устройства PopkaDisplay (драйвер mac/audio)
//          планшет: [nousb] — только Wi-Fi; [serial=номер] — провод USB сразу (иначе номер скажет сам планшет)
//          [pattern=номер дисплея] — только проверочная картинка на уже идущем дисплее (без своего сеанса)
// Ctrl+C — выход: AWDL вернётся, как было, дисплей исчезнет, в конце — разбор пути кадров.
import AppKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
func arg(_ name: String) -> String? { args.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) } }
let test = args.contains("test") || arg("test") != nil
let testText = arg("test") == "text"
let testMixed = arg("test") == "mixed"   // 2 с движения, 4 с одиночных перемен — как в работе
let testVideo = arg("test") == "video"   // ролик на весь экран (video=файл), как фильм в плеере
let testWeb = arg("test") == "web"       // страница WebKit: прокрутка как с трекпада или перетаскивание окна
let testCursor = arg("test") == "cursor"   // курсор сам ходит по кругу на нашем дисплее, 125 раз в секунду (как мышь)
let seconds = arg("sec").flatMap(Double.init)
let tracePath = arg("trace")

var o = EngineOptions()
if let h = arg("pi"), h != "find" { o.host = h }
o.retina = args.contains("retina")
o.tablet = args.contains("tablet")
if o.tablet { o.rateMbps = 100 }   // до планшета — не больше ~110 Мбит/с (docs/RESEARCH.md, «Планшет»)
o.tabletPoints = arg("points").flatMap(Int.init) ?? o.tabletPoints
o.usb = !args.contains("nousb")          // провод USB до планшета, когда воткнут
o.tabletSerial = arg("serial") ?? ""     // серийный номер планшета (иначе — узнать у него, по Wi-Fi)
o.audioTest = arg("audio") ?? ""         // звук монитора Pi: tone | clicks (без звукового устройства)
if o.audioTest == "device" { o.audio = true; o.audioTest = "" }   // звук — от устройства PopkaDisplay
o.iface = arg("iface") ?? ""              // только через этот интерфейс (en0 — Wi-Fi, когда провод — главный путь)
o.rotation = Int(arg("rot") ?? "0") ?? 0   // монитор Pi повёрнут по часовой: 90, 180, 270
o.bitrateMbps = arg("br").flatMap(Double.init) ?? o.bitrateMbps
o.maxQP = arg("maxqp").flatMap(Int.init) ?? o.maxQP
o.rateMbps = arg("rate").flatMap(Double.init) ?? o.rateMbps
o.videoCursor = args.contains("videocursor")
o.lossPercent = arg("loss").flatMap(Double.init) ?? 0
o.burstLen = arg("burst").flatMap(Int.init) ?? 0
o.killEvery = arg("kill").flatMap(Double.init) ?? 0
o.stallMs = arg("stall").flatMap(Double.init) ?? 0
o.stallEvery = arg("stallevery").flatMap(Double.init) ?? 4
o.quality = args.contains("quality") || arg("quality") != nil
o.muteMs = arg("mute").flatMap(Double.init) ?? 0

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var idle = PiIdle()
if let p = arg("dim").flatMap(Int.init) { idle.dim = true; idle.percent = p }
if let a = arg("after").flatMap(Int.init) { idle.delay = a }
var engine = Engine(options: o)
engine.idle = idle
var pattern: TestPattern?
var video: VideoTest?
var web: WebTest?
var finishing = false

func finish(_ code: Int32 = 0) {
  guard !finishing else { return }
  finishing = true
  web?.stop()
  engine.stop { summary, offset in
    print(summary)
    if let q = engine.quality { print(q.finish(dir: arg("quality") ?? "reports/quality")) }
    if let p = tracePath { engine.trace.csv(p, offset: offset) }
    exit(code)
  }
}

func onState(_ st: EngineState) {
  switch st {
  case .running(let m):
    print(String(format: "монитор Pi: «%@» %d×%d @ %.4f Гц, %d×%d мм", m.name, m.width, m.height, m.refreshHz, m.mmW, m.mmH))
    guard let id = engine.displayID else { return }
    let b = CGDisplayBounds(id)
    print("дисплей \(id): \(Int(b.width))×\(Int(b.height)) точек\(o.retina ? " (Retina)" : ""), захват идёт; HEVC \(Int(o.bitrateMbps)) Мбит/с, потолок QP \(o.maxQP)")
    if testVideo {
      guard let p = arg("video") else { print("test=video: нужен video=файл.mp4"); finish(1); return }
      video = VideoTest(displayID: id, url: URL(fileURLWithPath: p))
    } else if testWeb {
      web = WebTest(displayID: id, drag: arg("mode") == "drag", still: arg("mode") == "still")
    } else if test { pattern = TestPattern(displayID: id, text: testText, mixed: testMixed) }   // test=cursor — и полоса
    if testCursor {
      let t = Thread {
        var a = 0.0
        while !finishing {
          let b = CGDisplayBounds(id)
          CGWarpMouseCursorPosition(CGPoint(x: b.midX + 400 * cos(a), y: b.midY + 300 * sin(a)))
          a += 0.08
          usleep(8000)
        }
      }
      t.qualityOfService = .userInteractive
      t.start()
    }
    if let b = arg("brightness").flatMap(Int.init) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { print("яркость: ставлю \(b) %"); engine.setBrightness(b) }
    }
    if let sec = seconds { DispatchQueue.main.asyncAfter(deadline: .now() + sec) { finish() } }
  case .pairing(.needed):
    print("Mac и Малинка не сопряжены — прошу Малинку показать код…")
    engine.pair()
  case .pairing(.enterCode), .pairing(.wrongCode):
    if case .pairing(.wrongCode) = st { print("код не совпал") }
    print("Введите код с монитора Малинки: ", terminator: "")
    DispatchQueue.global().async {
      guard let line = readLine() else { return }
      DispatchQueue.main.async { engine.submitCode(line) }
    }
  case .pairing(.failed(let why)):
    print("сопряжение: \(why)")
    finish(1)
  case .stopped(let why?):
    print(why)
    if !finishing { exit(1) }
  case .capturePermissionNeeded:
    print("захват: нужен доступ к записи экрана")
    if !finishing { exit(1) }
  default: break
  }
}
func startEngine(_ e: Engine) {
  engine = e
  engine.onSecond = { print($0.text) }
  engine.onBrightness = { print("яркость монитора: " + ($0.map { "\($0) %" } ?? "монитор не отвечает по DDC/CI")) }
  engine.onState = onState
  engine.onNote = { print($0) }
  do { try engine.start() } catch { print(error.localizedDescription); exit(1) }
  print("Pi: \(engine.options.host) → \(engine.piAddress ?? "?")")
  // Pi не ответил за 10 с — выход
  DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
    if case .connecting = engine.state, engine.mode == nil {
      print("Pi не отвечает (\(engine.piAddress ?? engine.options.host):\(Proto.port)) — служба popka-rx запущена?")
      finish(1)
    }
  }
}

// pattern=номер дисплея — только проверочная картинка (test, test=text, test=mixed) на уже идущем дисплее, без своего
// сеанса: например, на дисплее планшета из программы в трее (номер — в её журнале: «планшет: дисплей N»)
if let p = arg("pattern").flatMap(UInt32.init) {
  pattern = TestPattern(displayID: p, text: testText, mixed: testMixed)
  print("проверочная картинка на дисплее \(p) — \(Int(seconds ?? 10)) с")
  DispatchQueue.main.asyncAfter(deadline: .now() + (seconds ?? 10)) { exit(0) }
  app.run()
}

// без pi= (или pi=find) — найти Pi в сети (Bonjour) и подключиться к первому; планшет — только по адресу
let discovery = Discovery()
if o.host.isEmpty && o.tablet { print("планшет: нужен pi=адрес планшета"); exit(2) }
if o.host.isEmpty {
  var done = false
  discovery.onChange = { list in
    guard !done, let pi = list.first else { return }
    done = true
    print("найден в сети: \(pi.name) — монитор «\(pi.monitor)», ключ \(pi.id)…\(pi.paired ? ", сопряжён" : "")")
    Discovery.resolve(pi) { addr, why in
      guard let addr else { print("адрес не узнать (\(why))"); exit(1) }
      print("адрес \(addr) (\(why))")
      var o2 = o
      o2.host = addr
      let e = Engine(options: o2)
      e.idle = idle
      startEngine(e)
    }
  }
  discovery.start()
} else {
  startEngine(engine)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigs = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
  let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  s.setEventHandler { finish() }
  s.resume()
  return s
}
app.run()

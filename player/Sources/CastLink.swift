import Foundation

/// The film on PopkaDisplay's screens — the Raspberry Pi's monitor («TV») and the tablet — through PopkaDisplay's hub
/// (its menu-bar app, ws://127.0.0.1:47800; protocol: PopkaDisplay docs/VIDEO.md, «PopkaTV»). The same talk as the
/// PopkaTV receiver: `live` + binary `frame`s (H.264 Annex B, from `CastEngine`), `cast` per screen from a key frame,
/// `stop`; `film` — what is open, for the ▶ circles and the player row in PopkaDisplay's menu; it asks back with
/// `want`, `control`, and — the Pi's keyboard with the MacBook's lid closed — `playpause`, `pause`, `seek`.
@MainActor
final class CastLink: ObservableObject {
    struct Screen: Identifiable, Equatable { let id: String; let name: String }
    /// Screens the hub can show on now (empty: PopkaDisplay is not running, or both are busy).
    @Published private(set) var screens: [Screen] = []
    /// Screens the user chose for the film (kept across episodes while the player is open).
    @Published private(set) var chosen: Set<String> = []
    /// Screens whose first frame is up.
    @Published private(set) var shown: Set<String> = []
    @Published private(set) var live = false
    /// A screen shows the film: the Mac's picture gives way to the plate.
    var covered: Bool { live && !shown.isEmpty }
    @Published private(set) var message = ""
    weak var player: PlayerModel?
    let engine: CastEngine

    private var task: URLSessionWebSocketTask?
    private var connected = false
    private var sid = ""
    private var serial = 0
    private var pending: Set<String> = []        // cast at the next key frame
    private var picture = false
    private var messageTimer: Timer?
    private var lastFilm: [String: Any]?

    init(engine: CastEngine) {
        self.engine = engine
        engine.onKey = { [weak self] in MainActor.assumeIsolated { self?.keyFrame() } }
        connect()
        #if DEBUG
        // Checks without the mouse (debug builds): player/tools/poke cast monitor — the same as the screen's button.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.popka.popkatv.local.debug.cast"), object: nil, queue: .main) { [weak self] note in
            let id = note.object as? String ?? ""
            MainActor.assumeIsolated { if !id.isEmpty { self?.toggle(id); self?.player?.poke() } }
        }
        #endif
    }

    static func title(_ id: String) -> String { id == "monitor" ? L("TV", "ТВ") : id == "tablet" ? L("Tablet", "Планшет") : id }
    /// «Playing on the TV and the tablet».
    static func place(_ ids: [String]) -> String {
        let names = ids.sorted { $0 == "monitor" && $1 != "monitor" }.map {
            $0 == "monitor" ? L("the TV", "ТВ") : $0 == "tablet" ? L("the tablet", "планшете") : $0
        }
        return names.joined(separator: L(" and ", " и "))
    }

    // MARK: the user and the player

    func toggle(_ id: String) {
        if chosen.contains(id) { remove(id, stop: true) } else { chosen.insert(id); add(id) }
    }

    /// The film's first frame is up (or gone: another episode, the player closed). Gone — the screens let go (they fade
    /// to their clock); up again — they take the new film.
    func pictureReady(_ ready: Bool) {
        guard ready != picture else { return }
        picture = ready
        filmChanged()
        if ready { if !chosen.isEmpty { startLive() } } else { stopLive("picture") }
    }

    /// The player closed: nothing chosen any more.
    func leftPlayer() {
        stopLive("left")
        chosen.removeAll()
        filmChanged()
    }

    private func add(_ id: String) {
        guard picture else { return }
        if !live { startLive(); return }
        pending.insert(id)
        engine.askKeyFrame()
    }

    private func remove(_ id: String, stop: Bool) {
        chosen.remove(id); shown.remove(id); pending.remove(id)
        if live, stop { send(["t": "stop", "sid": sid, "screen": id]) }
        if chosen.isEmpty { stopLive("none") }
    }

    private func startLive() {
        guard connected, !live, !chosen.isEmpty else { return }
        serial += 1
        sid = "popkatv-local-\(UInt32(truncatingIfNeeded: Int(machMs()))):\(serial)"
        live = true; shown.removeAll()
        pending = chosen
        send(["t": "live", "sid": sid, "codec": "h264"])
        // Frames go straight from the encoder's thread (the WebSocket task keeps the order of sends): the main thread
        // may be busy drawing.
        let socket = task
        engine.start(sid: sid) { data in socket?.send(.data(data)) { _ in } }
        debugLog("cast live \(sid) → \(chosen.sorted())")
    }

    private func stopLive(_ why: String) {
        guard live else { return }
        engine.stop()
        send(["t": "stop", "sid": sid])
        live = false; shown.removeAll(); pending.removeAll()
        debugLog("cast stop \(sid) (\(why))")
    }

    /// A key frame went to the hub: the screens waiting for one start from it. The frame stamped `ms` is shown at
    /// `epoch + ms` on the Mac's clock, and the screen shows a frame at `at + (ms/1000 − media)`: so `media` is `at`
    /// counted from the epoch.
    private func keyFrame() {
        guard live, !pending.isEmpty else { return }
        let at = machMs()
        let media = (at - CastEngine.epoch) / 1000
        for id in pending.sorted() {
            send(["t": "cast", "sid": sid, "screen": id, "mode": "live", "media": media, "rate": 1, "at": at,
                  "title": player?.filmTitle ?? ""])
        }
        debugLog("cast \(sid): key frame → cast \(pending.sorted())")
        pending.removeAll()
    }

    // MARK: the hub

    private func connect() {
        guard let url = URL(string: "ws://127.0.0.1:47800") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        send(["t": "hello", "app": "PopkaTV"])
        lastFilm = nil
        filmChanged()
        receive(task)
    }

    /// What PopkaDisplay's menu shows of the film: whether one is open (then a ▶ circle by each screen) and its player
    /// row: the title, season and episode, where it is (whole seconds), whether it plays, whether there is an episode
    /// either side. Sent when any of it changes.
    func filmChanged() {
        guard let player else { return }
        let on = player.current != nil
        var film: [String: Any] = ["t": "film", "on": on]
        if on, let now = player.current {
            film["title"] = player.filmTitle
            film["series"] = now.episode != nil
            film["season"] = now.episode?.season ?? 0
            film["episode"] = now.episode?.number ?? 0
            film["position"] = player.position.rounded(.down)
            film["duration"] = player.duration.rounded()
            film["playing"] = player.playing
            film["canPrevious"] = player.canSwitch(-1)
            film["canNext"] = player.canSwitch(1)
        }
        guard (film as NSDictionary) != (lastFilm as NSDictionary?) else { return }
        lastFilm = film
        send(film)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.task === task else { return }
                    switch result {
                    case .failure: self.lost()
                    case .success(let message):
                        if !self.connected { self.connected = true; if self.picture && !self.chosen.isEmpty { self.startLive() } }
                        if case .string(let text) = message, let data = text.data(using: .utf8),
                           let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.handle(m) }
                        self.receive(task)
                    }
                }
            }
        }
    }

    /// PopkaDisplay quit or is not running: no screens; try again every 2 s.
    private func lost() {
        task?.cancel(); task = nil; connected = false
        if live { engine.stop(); live = false }
        screens = []; shown.removeAll(); pending.removeAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connect() }
    }

    private func send(_ value: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func handle(_ m: [String: Any]) {
        let type = m["t"] as? String ?? ""
        let screen = m["screen"] as? String ?? ""
        let mine = (m["sid"] as? String) == sid && live
        switch type {
        case "state":
            screens = ((m["screens"] as? [[String: Any]]) ?? []).map { Screen(id: $0["id"] as? String ?? "", name: $0["name"] as? String ?? "") }
            for id in chosen where !screens.contains(where: { $0.id == id }) { remove(id, stop: false) }
        case "shown" where mine:
            shown.insert(screen)
        case "error" where mine, "stopped" where mine:
            if chosen.contains(screen) {
                remove(screen, stop: false)
                let text = m["msg"] as? String ?? ""
                if type == "error" { say(L("Could not show on the \(Self.title(screen)): ", "Не получилось показать на \(Self.title(screen)): ") + text) }
                // PopkaDisplay speaks Russian («закрыто клавишей Esc у Малинки»): in English, just what happened.
                else if !text.isEmpty { say(Lang.russian ? text : "Taken off the \(Self.title(screen))") }
            }
        // PopkaDisplay asks (the Pi's keyboard with the MacBook's lid closed).
        case "playpause" where mine: player?.togglePlay(); player?.poke()
        case "pause" where mine: player?.pause()
        case "seek" where mine: player?.step((m["by"] as? Double) ?? Double((m["by"] as? Int) ?? 0)); player?.poke()
        // PopkaDisplay's menu, its player row: ⏯, ⏮ ⏭ — the episode either side, the timeline — a place in seconds.
        case "control":
            guard let player, player.current != nil else { return }
            switch m["do"] as? String ?? "" {
            case "playpause": player.togglePlay(); player.poke()
            case "seek": player.seek(to: (m["position"] as? Double) ?? Double((m["position"] as? Int) ?? 0)); player.poke()
            case "previous": player.switchEpisode(-1)
            case "next": player.switchEpisode(1)
            default: break
            }
        // PopkaDisplay's menu: the ▶ circle by a screen — the same as this player's own button. Taking the film back
        // comes as `stopped` with no message.
        case "want":
            guard screens.contains(where: { $0.id == screen }) else { return }
            if (m["on"] as? Bool) == true { if !chosen.contains(screen) { chosen.insert(screen); add(screen) } }
            else if chosen.contains(screen) { remove(screen, stop: true) }
        default: break
        }
        if type != "pong" { debugLog("hub \(type) \(screen) \(m["msg"] as? String ?? "")") }
    }

    private func say(_ text: String) {
        message = text
        messageTimer?.invalidate()
        messageTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.message = "" }
        }
    }
}

import AVFoundation
import AppKit
import Combine

/// The film being played: AVPlayer on the Mac (picture and sound), its place saved in the library, and — through
/// `CastLink` and `CastEngine` — the same picture on PopkaDisplay's screens, in step with the Mac's sound.
@MainActor
final class PlayerModel: ObservableObject {
    @Published private(set) var current: Playable?
    /// The user's intent: playing (the Mac may start a moment later while the film is on a screen).
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    /// The first frame is on the Mac's screen.
    @Published private(set) var ready = false
    @Published private(set) var error = ""
    /// Bumped to bring the controls back (a key, the Pi's keyboard, the menu).
    @Published private(set) var controlsPoke = 0

    let player = AVPlayer()
    let layer = AVPlayerLayer()
    let engine = CastEngine()
    let cast: CastLink
    let library: Library
    var onClose: (() -> Void)?

    private var item: AVPlayerItem?
    private var observers: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var pendingPause: DispatchWorkItem?
    private var lastSaved = 0.0
    private var openSerial = 0

    init(library: Library) {
        self.library = library
        cast = CastLink(engine: engine)
        player.automaticallyWaitsToMinimizeStalling = false
        layer.player = player
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        cast.player = self
        observers.append(layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.pictureReady(ready) } }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
    }

    var filmTitle: String {
        guard let current else { return "" }
        guard let e = current.episode else { return current.title.name }
        return "\(current.title.name) · " + L("S\(e.season) E\(e.number)", "\(e.season) сезон, \(e.number) серия")
    }

    var episodeTitle: String {
        guard let e = current?.episode else { return "" }
        return e.title.isEmpty ? L("Episode \(e.number)", "Серия \(e.number)") : e.title
    }

    func canSwitch(_ step: Int) -> Bool {
        guard let c = current, let e = c.episode else { return false }
        return library.neighbour(c.title, of: e, step) != nil
    }

    func poke() { controlsPoke += 1 }

    // MARK: open and close

    func open(_ playable: Playable, fromStart: Bool = false) {
        saveProgress()
        pendingPause?.cancel(); pendingPause = nil
        cast.pictureReady(false)            // the screens let go of the old film
        engine.setSource(nil)
        openSerial += 1
        let serial = openSerial
        current = playable
        ready = false; error = ""; position = 0; duration = 0; lastSaved = 0
        let asset = AVURLAsset(url: playable.url)
        let item = AVPlayerItem(asset: asset)
        self.item = item
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        player.pause()                      // the rate outlives the item: the new one starts when ready, from its place
        player.replaceCurrentItem(with: item)
        playing = true
        let resume = fromStart ? 0 : library.resumePosition(playable.key)
        Task { [weak self] in
            do {
                let (length, tracks) = try await (asset.load(.duration), asset.loadTracks(withMediaType: .video))
                guard let self, self.openSerial == serial else { return }
                self.duration = length.seconds.isFinite ? length.seconds : 0
                guard let track = tracks.first else { self.error = L("This file has no picture.", "В этом файле нет картинки."); return }
                let (fps, size, formats) = try await (track.load(.nominalFrameRate), track.load(.naturalSize), track.load(.formatDescriptions))
                await self.waitReady(item)
                guard self.openSerial == serial else { return }
                if resume > 0 {
                    self.position = resume
                    await self.player.seek(to: CMTime(seconds: resume, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard self.openSerial == serial else { return }
                if let timebase = item.timebase {
                    self.engine.setSource(CastEngine.Source(asset: asset, track: track, timebase: timebase, fps: Double(fps > 0 ? fps : 24), size: size))
                }
                if self.playing { self.player.playImmediately(atRate: 1) }
                debugLog(String(format: "open: %@ %.0f×%.0f %.2f fps, %.0f s, from %.0f s", self.codecName(formats.first), size.width, size.height, fps, self.duration, resume))
            } catch {
                guard let self, self.openSerial == serial else { return }
                self.error = L("This file cannot be played: ", "Этот файл не воспроизвести: ") + error.localizedDescription
            }
        }
        NowPlaying.shared.update(self)
        cast.filmChanged()
    }

    private func waitReady(_ item: AVPlayerItem) async {
        for _ in 0..<200 where item.status == .unknown { try? await Task.sleep(for: .milliseconds(20)) }
        if item.status == .failed { error = L("This file cannot be played: ", "Этот файл не воспроизвести: ") + (item.error?.localizedDescription ?? "") }
    }

    private func codecName(_ format: CMFormatDescription?) -> String {
        guard let format else { return "?" }
        let code = CMFormatDescriptionGetMediaSubType(format)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> $0) & 0xFF))) }
        return String(chars)
    }

    func close() {
        saveProgress()
        pendingPause?.cancel(); pendingPause = nil
        openSerial += 1
        cast.pictureReady(false)
        cast.leftPlayer()
        engine.setSource(nil)
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil
        current = nil; playing = false; ready = false
        Wakefulness.shared.film(false)
        NowPlaying.shared.update(self)
        cast.filmChanged()
        onClose?()
    }

    /// ⏮ ⏭ — the episode either side (the menu row of PopkaDisplay too); the screens stay chosen.
    func switchEpisode(_ step: Int) {
        guard let c = current, let e = c.episode, let next = library.neighbour(c.title, of: e, step) else { return }
        open(Playable(title: c.title, episode: next), fromStart: step > 0 && library.progress[next.id]?.watched == true)
    }

    private func ended() {
        guard let c = current else { return }
        library.save(c.key, position: duration, duration: duration, watched: true)
        if let e = c.episode, let next = library.neighbour(c.title, of: e, 1) {
            open(Playable(title: c.title, episode: next), fromStart: true)
        } else {
            close()
        }
    }

    private func pictureReady(_ isReady: Bool) {
        guard current != nil else { return }
        if isReady && !ready { ready = true; cast.pictureReady(true) }
    }

    // MARK: play, pause, seek

    func togglePlay() { playing ? pause() : play() }

    func play() {
        guard current != nil, !playing else { return }
        playing = true
        if let work = pendingPause {   // the Mac has not paused yet: just go on
            work.cancel(); pendingPause = nil
            engine.resync()
            update()
            return
        }
        if let horizon = engine.freezeHorizon() { start(after: horizon) } else { player.playImmediately(atRate: 1) }
        update()
    }

    func pause() {
        guard current != nil, playing else { return }
        playing = false
        if let horizon = engine.freezeHorizon() {
            // The screen has frames up to `horizon`: the Mac pauses when the last of them is shown.
            let pressed = machMs()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingPause = nil
                    self.player.pause()
                    self.engine.resync()
                    debugLog(String(format: "pause: Mac paused %.0f ms after the press", machMs() - pressed))
                }
            }
            pendingPause = work
            let wait = max(0, horizon - machMs())
            DispatchQueue.main.asyncAfter(deadline: .now() + wait / 1000, execute: work)
            debugLog(String(format: "pause: in %.0f ms (frames sent until then)", wait))
        } else {
            player.pause()
            engine.resync()
        }
        saveProgress()
        update()
    }

    /// ← → and ⏪ ⏩: from where the film is now.
    func step(_ by: Double) {
        guard current != nil else { return }
        seek(to: player.currentTime().seconds + by)
    }

    func seek(to seconds: Double) {
        guard current != nil else { return }
        let target = max(0, min(duration > 1 ? duration - 0.5 : seconds, seconds))
        position = target
        let time = CMTime(seconds: target, preferredTimescale: 600)
        let serial = openSerial
        if playing, let horizon = engine.freezeHorizon() {
            // On a screen: the Mac stops, jumps, and starts no sooner than the screen can have the new frames.
            pendingPause?.cancel(); pendingPause = nil
            player.pause()
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, finished, self.openSerial == serial else { return }
                        if self.playing { self.start(after: horizon) } else { self.engine.resync() }
                    }
                }
            }
        } else {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async { MainActor.assumeIsolated { if finished, self?.openSerial == serial { self?.engine.resync() } } }
            }
        }
        saveProgress(at: target)
        update()
    }

    /// While on a screen: the Mac starts at a set host moment — after the frames the screen already has, and late
    /// enough for the first new frame to get there.
    private func start(after horizon: Double) {
        let serial = openSerial
        let pressed = machMs()
        guard player.currentItem?.status == .readyToPlay else { player.playImmediately(atRate: 1); engine.resync(); return }
        player.preroll(atRate: 1) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.playing, self.openSerial == serial, self.player.rate == 0 else { return }
                    let at = max(machMs() + CastEngine.startLead, horizon)
                    let from = self.player.currentTime()
                    self.player.setRate(1, time: from, atHostTime: CMTime(value: Int64(at * 1e6), timescale: 1_000_000_000))
                    self.engine.resync(from: from)
                    debugLog(String(format: "play: Mac starts %.0f ms after the press (from %.3f s)", at - pressed, from.seconds))
                }
            }
        }
    }

    // MARK: time

    private func tick(_ time: CMTime) {
        guard current != nil else { return }
        if time.seconds.isFinite { position = time.seconds }
        if let item, item.duration.seconds.isFinite, item.duration.seconds > 0 { duration = item.duration.seconds }
        if abs(position - lastSaved) >= 5 { saveProgress() }
        update()
    }

    private func update() {
        Wakefulness.shared.film(playing && current != nil)
        NowPlaying.shared.update(self)
        cast.filmChanged()
    }

    private func saveProgress(at: Double? = nil) {
        guard let c = current, duration > 0 else { return }
        let p = at ?? player.currentTime().seconds
        guard p.isFinite else { return }
        lastSaved = p
        library.save(c.key, position: p, duration: duration)
    }
}

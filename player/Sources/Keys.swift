import AppKit
import MediaPlayer

/// The Mac's keys. Space — pause/play, ← → — 10 s, Esc — leave the film / the page / full screen, F — full screen.
@MainActor
final class KeyControl {
    static let shared = KeyControl()
    private var monitor: Any?
    func install(_ app: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak app] event in
            nonisolated(unsafe) let key = event
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let app else { return false }
                return Self.handle(key, app)
            }
            return consumed ? nil : event
        }
    }
    private static func handle(_ event: NSEvent, _ app: AppModel) -> Bool {
        guard !(event.window?.firstResponder is NSText) else { return false }
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return false }
        let player = app.player.current != nil
        switch event.keyCode {
        case 49 where player:                                   // space
            if !event.isARepeat { app.player.togglePlay(); app.player.poke() }
            return true
        case 123 where player, 124 where player:                // ← →
            app.player.step(event.keyCode == 124 ? 10 : -10); app.player.poke(); return true
        case 53:                                                // esc
            if player { app.player.close(); return true }
            if app.page != .home { app.back(); return true }
            if let window = event.window, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil); return true }
            return false
        case 3:                                                 // F
            event.window?.toggleFullScreen(nil); return true
        default:
            return false
        }
    }
}

/// The Mac's media keys (⏯ and ⏪ ⏩ on the keyboard, the play/pause of AirPods and other headphones) and «Now Playing»
/// in Control Center. While a film is open — here or on PopkaDisplay's screens — the app is the one playing: ⏯ —
/// pause/play, ⏪ ⏩ — 10 s; a place on Control Center's timeline — there. The film closed — the keys go back to Music.
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()
    private weak var model: PlayerModel?
    private var active = false
    private var last: [String: Any] = [:]

    func update(_ model: PlayerModel) {
        self.model = model
        let open = model.current != nil && model.duration > 0
        if open != active {
            active = open
            open ? take() : release()
        }
        guard open else { return }
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: model.filmTitle,
            MPMediaItemPropertyPlaybackDuration: model.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: model.position.rounded(.down),
            MPNowPlayingInfoPropertyPlaybackRate: model.playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        let center = MPNowPlayingInfoCenter.default()
        if (info as NSDictionary) != (last as NSDictionary) { last = info; center.nowPlayingInfo = info }
        let state: MPNowPlayingPlaybackState = model.playing ? .playing : .paused
        if center.playbackState != state { center.playbackState = state }
    }

    private func take() {
        let c = MPRemoteCommandCenter.shared()
        c.togglePlayPauseCommand.addTarget { _ in Self.run { $0.togglePlay(); $0.poke() } }
        c.playCommand.addTarget { _ in Self.run { $0.play(); $0.poke() } }
        c.pauseCommand.addTarget { _ in Self.run { $0.pause(); $0.poke() } }
        c.nextTrackCommand.addTarget { _ in Self.run { $0.step(10) } }
        c.previousTrackCommand.addTarget { _ in Self.run { $0.step(-10) } }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { _ in Self.run { $0.step(10) } }
        c.skipBackwardCommand.addTarget { _ in Self.run { $0.step(-10) } }
        c.changePlaybackPositionCommand.addTarget { e in
            let at = (e as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            return Self.run { $0.seek(to: at); $0.poke() }
        }
    }

    private func release() {
        let c = MPRemoteCommandCenter.shared()
        for command in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.nextTrackCommand, c.previousTrackCommand,
                        c.skipForwardCommand, c.skipBackwardCommand, c.changePlaybackPositionCommand] {
            command.removeTarget(nil)
        }
        last = [:]
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    nonisolated private static func run(_ action: @escaping @MainActor (PlayerModel) -> Void) -> MPRemoteCommandHandlerStatus {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let model = NowPlaying.shared.model, NowPlaying.shared.active else { return }
                action(model)
            }
        }
        return .success
    }
}

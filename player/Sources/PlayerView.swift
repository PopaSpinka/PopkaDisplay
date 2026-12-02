import SwiftUI
import AppKit
import AVFoundation

/// The film on the Mac: AVPlayerLayer, fitted whole.
struct VideoSurface: NSViewRepresentable {
    let layer: AVPlayerLayer
    func makeNSView(context: Context) -> Host { let v = Host(); v.video = layer; return v }
    func updateNSView(_ view: Host, context: Context) { view.video = layer }
    final class Host: NSView {
        var video: AVPlayerLayer? {
            didSet {
                guard video !== oldValue else { return }
                oldValue?.removeFromSuperlayer()
                wantsLayer = true
                layer?.backgroundColor = NSColor.black.cgColor
                if let video { layer?.addSublayer(video) }
                needsLayout = true
            }
        }
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            video?.frame = bounds
            CATransaction.commit()
        }
    }
}

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    /// The film on PopkaDisplay's screens: the TV and Tablet buttons; the Mac's picture steps aside.
    @ObservedObject var cast: CastLink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bcScene) private var scene
    @State private var controls = true
    @State private var dragging = false
    @State private var target = 0.0
    @State private var hideTask: Task<Void, Never>?
    @State private var overTimeline = false
    private var playing: Bool { model.playing }
    private var duration: Double { max(0, model.duration) }
    private var position: Double { dragging ? target : model.position }
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                VideoSurface(layer: model.layer).ignoresSafeArea()
                    .opacity(model.ready && !cast.covered ? 1 : 0)
                    .animation(.easeInOut(duration: 0.4), value: model.ready && !cast.covered)
                    .accessibilityHidden(true)
                if cast.covered { castPlate.transition(.opacity).allowsHitTesting(false) }
                if !model.ready && model.error.isEmpty { BCDots() }
                // A click shows or hides the controls, a double click — full screen; the mouse moving brings them back.
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(count: 2) { NSWindow.main?.toggleFullScreen(nil) }
                    .onTapGesture { toggleControls() }
                    .onContinuousHover { phase in if case .active = phase { reveal() } }
                    .accessibilityLabel(controls ? L("Hide controls", "Скрыть управление") : L("Show controls", "Показать управление"))
                    .accessibilityAddTraits(.isButton)
                if controls {
                    let s = scene.scale
                    LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 140 * s).frame(maxHeight: .infinity, alignment: .top).allowsHitTesting(false)
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 160 * s).frame(maxHeight: .infinity, alignment: .bottom).allowsHitTesting(false)
                    ZStack(alignment: .topLeading) {
                        BCGlassButton(icon: "back", label: L("Back", "Назад"), size: BC.pill * s) { model.close() }
                            .position(x: (BC.gutter + BC.pill / 2) * s, y: (BC.headerY + BC.pill / 2) * s)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.current?.title.name ?? "").font(BC.font(17 * s, bold: true)).foregroundStyle(.white).lineLimit(1)
                            if model.current?.episode != nil {
                                Text(subtitle).font(BC.font(13 * s)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                            }
                        }
                        .frame(width: max(0, geometry.size.width / 2), alignment: .leading)
                        .position(x: (BC.gutter + BC.pill + 16) * s + geometry.size.width / 4, y: (BC.headerY + BC.pill / 2) * s)
                        .allowsHitTesting(false)
                        // TV, then Tablet, from the left, at the right edge.
                        let screens = cast.screens.sorted { $0.id == "monitor" && $1.id != "monitor" }
                        ForEach(Array(screens.enumerated()), id: \.element.id) { index, screen in
                            let slot = CGFloat(screens.count - 1 - index)
                            castButton(screen.id, size: BC.pill * s)
                                .position(x: geometry.size.width - (BC.gutter + BC.pill / 2 + slot * (BC.pill + 12)) * s,
                                          y: (BC.headerY + BC.pill / 2) * s)
                        }
                    }
                    VStack {
                        Spacer()
                        HStack(spacing: 34 * s) {
                            if model.current?.episode != nil {
                                glassButton("backward.end.fill", L("Previous episode", "Предыдущая серия"), size: 56 * s) { model.switchEpisode(-1) }
                                    .disabled(!model.canSwitch(-1)).opacity(model.canSwitch(-1) ? 1 : 0.35)
                            }
                            glassButton(playing ? "pause.fill" : "play.fill", playing ? L("Pause", "Пауза") : L("Play", "Воспроизвести"), size: 78 * s) {
                                model.togglePlay(); scheduleHide()
                            }.contentTransition(.opacity)
                            if model.current?.episode != nil {
                                glassButton("forward.end.fill", L("Next episode", "Следующая серия"), size: 56 * s) { model.switchEpisode(1) }
                                    .disabled(!model.canSwitch(1)).opacity(model.canSwitch(1) ? 1 : 0.35)
                            }
                        }
                        Spacer()
                        timeline
                    }
                    .padding(.horizontal, BC.gutter * s)
                    .padding(.top, 20).padding(.bottom, 24)
                    .transition(.opacity)
                }
                if !cast.message.isEmpty {
                    Text(cast.message).font(.callout).padding(.horizontal, 18).padding(.vertical, 10)
                        .glassEffect(in: .capsule).foregroundStyle(.white)
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, (BC.headerY + BC.pill + 16) * scene.scale)
                        .transition(.opacity).allowsHitTesting(false)
                }
                if !model.error.isEmpty {
                    Text(model.error).foregroundStyle(.white).padding(24).glassEffect(in: .rect(cornerRadius: 20))
                        .frame(maxWidth: 520).padding(32)
                }
            }
        }
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel(); NSCursor.setHiddenUntilMouseMoves(false) }
        .onChange(of: playing) { _, _ in
            withAnimation(.easeInOut(duration: 0.2)) { controls = true }; scheduleHide()
        }
        .onChange(of: model.controlsPoke) { _, _ in reveal() }
        .onChange(of: model.ready) { _, _ in scheduleHide() }
        .onChange(of: model.current) { _, _ in dragging = false; controls = true; scheduleHide() }
    }

    private var subtitle: String {
        guard let e = model.current?.episode else { return "" }
        return L("Season \(e.season), episode \(e.number)", "\(e.season) сезон, \(e.number) серия")
            + (e.title.isEmpty ? "" : " · " + e.title)
    }

    private var timeline: some View {
        HStack(spacing: 14) {
            Text(stamp(position)).frame(minWidth: duration >= 3600 ? 72 : 48, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.15)).glassEffect(.clear, in: .capsule)
                    Capsule().fill(.white).frame(width: geometry.size.width * min(1, max(0, duration > 0 ? position / duration : 0)))
                }.frame(height: overTimeline || dragging ? 10 : 8).frame(maxHeight: .infinity)
                    .animation(.easeOut(duration: 0.15), value: overTimeline || dragging)
                    .contentShape(Rectangle())
                    .onHover { overTimeline = $0; if $0 { hideTask?.cancel() } else { scheduleHide() } }
                    // A click or a drag puts the film where the pointer is; one seek on release.
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        guard duration > 0 else { return }
                        if !dragging { dragging = true; hideTask?.cancel() }
                        target = max(0, min(duration, value.location.x / geometry.size.width * duration))
                    }.onEnded { _ in
                        if dragging { model.seek(to: target) }
                        dragging = false; scheduleHide()
                    })
                    .accessibilityElement().accessibilityLabel(L("Playback position", "Позиция воспроизведения"))
                    .accessibilityValue(stamp(position) + L(" of ", " из ") + stamp(duration))
                    .accessibilityAdjustableAction { direction in model.step(direction == .increment ? 10 : -10) }
            }.frame(height: 48)
            Text(stamp(duration)).frame(minWidth: duration >= 3600 ? 72 : 48, alignment: .trailing)
        }.font(.callout.monospacedDigit()).foregroundStyle(.white)
    }

    /// «Playing on the TV»: the plate in place of the picture while the film is on the screens.
    private var castPlate: some View {
        let on = cast.chosen.sorted()
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(on.count == 1 && on[0] == "tablet" ? "tablet" : "tv").resizable().scaledToFit().frame(width: 26, height: 26)
                Text(L("Playing on ", "Воспроизводится на ") + CastLink.place(on)).font(.title2.weight(.medium))
            }.foregroundStyle(.white)
            Text(L("sound — here", "звук — здесь")).font(.callout).foregroundStyle(.white.opacity(0.6))
        }.offset(y: 100 * scene.scale).accessibilityElement(children: .combine)
    }

    /// A screen's button: glass when the film is here, white when it is on that screen.
    private func castButton(_ id: String, size: CGFloat) -> some View {
        let on = cast.chosen.contains(id)
        let label = on ? L("Watch here (take it off the \(CastLink.title(id)))", "Смотреть здесь (убрать с \(id == "monitor" ? "ТВ" : "планшета"))")
                       : L("Show on the \(CastLink.title(id)) (the sound stays here)", "Показать на \(id == "monitor" ? "ТВ" : "планшете") (звук останется здесь)")
        return Button {
            cast.toggle(id); scheduleHide()
        } label: {
            Image(id == "monitor" ? "tv" : "tablet").resizable().scaledToFit()
                .frame(width: size * 20 / 44, height: size * 20 / 44)
                .frame(width: size, height: size)
                .background { if on { Circle().fill(.white) } }
                .contentShape(Circle())
        }.buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
            .foregroundStyle(on ? Color.black : Color.white)
            .help(label).accessibilityLabel(label)
            .animation(.easeInOut(duration: 0.2), value: on)
    }

    private func glassButton(_ icon: String, _ label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size * 0.32, weight: .medium))
                .frame(width: size, height: size).contentShape(Circle())
        }.buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
            .foregroundStyle(.white).help(label).accessibilityLabel(label)
    }

    private func toggleControls() {
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: reduceMotion ? 0 : 0.2)) { controls.toggle() }
        if controls { scheduleHide() } else if playing { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    /// The mouse moved or a key was pressed: controls in, and away again 2 s later.
    private func reveal() {
        if !controls { withAnimation(.easeInOut(duration: reduceMotion ? 0 : 0.2)) { controls = true } }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard playing, model.ready, !dragging, !overTimeline, controls else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, playing, !dragging, !overTimeline else { return }
            withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.8)) { controls = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    private func stamp(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        if duration >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

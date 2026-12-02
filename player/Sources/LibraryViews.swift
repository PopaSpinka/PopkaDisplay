import SwiftUI
import AppKit

/// The library: «Continue watching», then the movies and the series as poster grids.
struct HomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    @Environment(\.bcScene) private var scene
    private var columns: [GridItem] { Array(repeating: GridItem(.fixed(BC.posterWidth), spacing: BC.gap), count: scene.columns) }
    private var movies: [Title] { library.titles.filter { $0.kind == .movie } }
    private var series: [Title] { library.titles.filter { $0.kind == .series } }
    var body: some View {
        ZStack(alignment: .topLeading) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 30) {
                    let continuing = library.continuing
                    if app.filter == .all, !continuing.isEmpty {
                        section(L("Continue watching", "Продолжить просмотр"), count: nil) {
                            ScrollView(.horizontal) {
                                HStack(spacing: BC.gap) {
                                    ForEach(continuing, id: \.playable.key) { entry in
                                        ContinueCard(app: app, playable: entry.playable, progress: entry.progress,
                                                     width: (scene.inner - 3 * BC.gap) / 4)
                                    }
                                }
                            }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
                        }
                    }
                    if app.filter != .series, !movies.isEmpty {
                        section(L("Movies", "Фильмы"), count: movies.count) { grid(movies) }
                    }
                    if app.filter != .movies, !series.isEmpty {
                        section(L("Series", "Сериалы"), count: series.count) { grid(series) }
                    }
                    if library.scanned, shownEmpty { empty }
                }
                .padding(.top, BC.top).padding(.bottom, 30)
                .frame(width: scene.inner, alignment: .leading)
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
            .frame(width: scene.inner, height: scene.height)
            // Rows scrolled up go under the header pills, fading out towards the window's top edge.
            .mask { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: BC.top / scene.height)) }
            .offset(x: BC.gutter)
            Color.clear.contentShape(Rectangle()).frame(width: scene.width, height: BC.top * 0.6)
                .gesture(WindowDragGesture())
        }.frame(width: scene.width, height: scene.height, alignment: .topLeading)
    }

    private var shownEmpty: Bool {
        switch app.filter {
        case .all: return library.titles.isEmpty
        case .movies: return movies.isEmpty
        case .series: return series.isEmpty
        }
    }

    private func section<Content: View>(_ title: String, count: Int?, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(BC.font(19, bold: true)).foregroundStyle(.white)
                if let count { Text("\(count)").font(BC.font(14)).foregroundStyle(Color(hex: 0x6f6f6f)) }
            }
            content()
        }
    }

    private func grid(_ titles: [Title]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: BC.gap) {
            ForEach(titles) { t in PosterCard(app: app, library: library, title: t) }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(library.titles.isEmpty ? L("The library is empty", "Библиотека пуста") : L("Nothing here yet", "Здесь пока ничего нет"))
                .font(BC.font(24, bold: true)).foregroundStyle(.white)
            Text(L("Put movies into Movies and series into Series (a folder per series, a folder per season) in",
                   "Положите фильмы в Movies, а сериалы — в Series (папка на сериал, в ней — папки сезонов) в папке"))
                .font(BC.font(15)).foregroundStyle(BC.grey)
            Text(library.root.path).font(.system(size: 14, design: .monospaced)).foregroundStyle(.white).textSelection(.enabled)
            Text(L("Formats: MP4, M4V, MOV (H.264, HEVC). MKV is not supported.", "Форматы: MP4, M4V, MOV (H.264, HEVC). MKV не поддерживается."))
                .font(BC.font(13)).foregroundStyle(Color(hex: 0x6f6f6f))
            HStack(spacing: 12) {
                CapsuleButton(text: L("Open the folder", "Открыть папку"), icon: "folder", prominent: true) { NSWorkspace.shared.open(library.root) }
                CapsuleButton(text: L("Choose another folder…", "Выбрать другую папку…")) { app.chooseFolder() }
            }.padding(.top, 6)
        }.padding(.top, 40)
    }
}

/// A poster in the grid: the poster file, or a frame with the name over it.
struct PosterCard: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    let title: Title
    @State private var hover = false
    private var progress: Progress? { title.kind == .movie ? library.progress[title.id] : nil }
    var body: some View {
        ZStack(alignment: .topLeading) {
            Thumb(poster: title.poster, video: title.frameSource)
            if title.poster == nil {
                LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(title.name).font(BC.font(15, bold: true)).foregroundStyle(.white).lineLimit(3)
                    .frame(width: BC.posterWidth - 24, height: BC.posterHeight - 18, alignment: .bottomLeading)
                    .offset(x: 12)
            }
            KindBadge(series: title.kind == .series).offset(x: 9, y: 9)
            if let p = progress, !p.watched, p.position > 5 {
                ProgressLine(fraction: p.fraction).frame(width: BC.posterWidth - 24).offset(x: 12, y: BC.posterHeight - 9)
            }
            if title.kind == .movie, progress?.watched == true { watchedMark.offset(x: BC.posterWidth - 26, y: 10) }
            RoundedRectangle(cornerRadius: 12).strokeBorder(hover ? Color(hex: 0x8a8a8a) : Color(hex: 0x333333), lineWidth: 1)
        }
        .frame(width: BC.posterWidth, height: BC.posterHeight)
        .scaleEffect(hover ? 1.02 : 1).animation(.easeOut(duration: 0.15), value: hover)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hover = $0 }
        .onTapGesture { app.choose(title) }
        .help(title.name)
        .contextMenu { TitleMenu(app: app, library: library, title: title) }
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton).accessibilityLabel(title.name)
        .accessibilityAction { app.choose(title) }
    }
    private var watchedMark: some View {
        ZStack { Circle().fill(Color(hex: 0x20c765)); Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) }
            .frame(width: 16, height: 16)
    }
}

/// The right click on a film.
struct TitleMenu: View {
    let app: AppModel
    let library: Library
    let title: Title
    var body: some View {
        if title.kind == .movie {
            Button(L("Play", "Смотреть")) { app.choose(title) }
            Button(L("Play from the beginning", "Смотреть с начала")) { app.play(Playable(title: title, episode: nil), fromStart: true) }
        } else {
            Button(L("Open", "Открыть")) { app.choose(title) }
        }
        let keys = title.kind == .movie ? [title.id] : title.episodes.map(\.id)
        Button(L("Mark as watched", "Отметить просмотренным")) { library.setWatched(keys, true) }
        Button(L("Mark as not watched", "Отметить непросмотренным")) { library.setWatched(keys, false) }
        Divider()
        Button(L("Show in Finder", "Показать в Finder")) {
            if let file = title.file ?? title.episodes.first?.url { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
    }
}

/// «Continue watching»: a frame of the film, its name, the episode, how far.
struct ContinueCard: View {
    @ObservedObject var app: AppModel
    let playable: Playable
    let progress: Progress?
    let width: CGFloat
    @State private var hover = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                Thumb(poster: nil, video: playable.url, radius: 10)
                Circle().fill(.black.opacity(0.45)).frame(width: 40, height: 40)
                    .overlay(Image(systemName: "play.fill").font(.system(size: 15)).foregroundStyle(.white))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).opacity(hover ? 1 : 0)
                if let progress { ProgressLine(fraction: progress.fraction).padding(.horizontal, 10).padding(.bottom, 8) }
                RoundedRectangle(cornerRadius: 10).strokeBorder(hover ? Color(hex: 0x8a8a8a) : Color(hex: 0x333333), lineWidth: 1)
            }.frame(width: width, height: width * 9 / 16)
            Text(playable.title.name).font(BC.font(14, bold: true)).foregroundStyle(.white).lineLimit(1)
            Text(subtitle).font(BC.font(12)).foregroundStyle(BC.grey).lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .onTapGesture { app.play(playable) }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }
    private var subtitle: String {
        let left = progress.map { max(0, $0.duration - $0.position) } ?? 0
        let minutes = Int((left / 60).rounded(.up))
        let rest = progress == nil ? L("next", "дальше") : L("\(minutes) min left", "осталось \(minutes) мин")
        guard let e = playable.episode else { return rest }
        return L("S\(e.season) E\(e.number)", "\(e.season) сезон, \(e.number) серия") + " · " + rest
    }
}

/// A series: the poster, the play button for the episode to watch now, seasons, episodes.
struct DetailsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    let title: Title
    @Environment(\.bcScene) private var scene
    @State private var season: Int?
    private var listWidth: CGFloat { scene.width - BC.gutter - BC.detailList - BC.gutter }
    private var listColumns: Int { max(2, Int(((listWidth + BC.episodeGap) / (BC.episodeWidth + BC.episodeGap)).rounded())) }
    private var cardWidth: CGFloat { (listWidth - CGFloat(listColumns - 1) * BC.episodeGap) / CGFloat(listColumns) }
    private var next: Episode? { library.nextEpisode(title) }
    private var chosen: Season? {
        let n = season ?? next?.season ?? title.seasons.first?.number
        return title.seasons.first { $0.number == n } ?? title.seasons.first
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            Thumb(poster: title.poster, video: title.frameSource)
                .frame(width: BC.detailPoster.width, height: BC.detailPoster.height)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(hex: 0x333333), lineWidth: 1))
                .offset(x: BC.gutter, y: BC.top)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title.name).font(BC.font(30, bold: true)).foregroundStyle(.white).lineLimit(2)
                    Text(meta).font(BC.font(14)).foregroundStyle(BC.grey).padding(.top, 6)
                    HStack(spacing: 12) {
                        if let next {
                            let started = library.resumePosition(next.id) > 0
                            CapsuleButton(text: (started ? L("Continue", "Продолжить") : L("Play", "Смотреть")) + " · "
                                          + L("S\(next.season) E\(next.number)", "\(next.season) сезон, \(next.number) серия"),
                                          icon: "play.fill", prominent: true) { app.play(Playable(title: title, episode: next)) }
                        } else if let first = title.episodes.first {
                            CapsuleButton(text: L("Watch again", "Смотреть снова"), icon: "arrow.counterclockwise", prominent: true) {
                                app.play(Playable(title: title, episode: first), fromStart: true)
                            }
                        }
                        CapsuleButton(text: L("Show in Finder", "Показать в Finder"), icon: "folder") {
                            if let f = title.episodes.first?.url { NSWorkspace.shared.activateFileViewerSelecting([f]) }
                        }
                    }.padding(.top, 20)
                    if title.seasons.count > 1 {
                        HStack(spacing: 10) {
                            ForEach(title.seasons, id: \.number) { s in
                                let on = s.number == chosen?.number
                                Button { season = s.number } label: {
                                    Text(L("Season \(s.number)", "Сезон \(s.number)")).font(BC.font(13, bold: true))
                                        .foregroundStyle(on ? Color.black : Color.white).padding(.horizontal, 16).frame(height: 32)
                                        .background(on ? Color.white : Color(hex: 0x1f1f1f), in: .capsule)
                                        .overlay(Capsule().strokeBorder(on ? .clear : Color(hex: 0x3a3a3a), lineWidth: 1))
                                        .contentShape(Capsule())
                                }.buttonStyle(.plain)
                            }
                        }.padding(.top, 26)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: BC.episodeGap), count: listColumns),
                              alignment: .leading, spacing: BC.episodeGap) {
                        ForEach(chosen?.episodes ?? []) { e in
                            EpisodeCard(app: app, library: library, title: title, episode: e, width: cardWidth, next: e == next)
                        }
                    }.padding(.top, 22).padding(.bottom, 24)
                }.frame(width: listWidth, alignment: .leading)
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
            .frame(width: listWidth, height: scene.height - BC.top)
            .offset(x: BC.gutter + BC.detailList, y: BC.top)
            Color.clear.contentShape(Rectangle()).frame(width: scene.width, height: BC.top * 0.6).gesture(WindowDragGesture())
        }.frame(width: scene.width, height: scene.height, alignment: .topLeading)
    }
    private var meta: String {
        let s = title.seasons.count, e = title.episodes.count
        return (s > 1 ? plural(s, "season", "seasons", "сезон", "сезона", "сезонов") + " · " : "")
            + plural(e, "episode", "episodes", "серия", "серии", "серий")
    }
}

struct EpisodeCard: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    let title: Title
    let episode: Episode
    let width: CGFloat
    let next: Bool
    @State private var hover = false
    var body: some View {
        let picture = (width - 4) * 9 / 16
        let p = library.progress[episode.id]
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8).fill(Color(hex: hover ? 0x222222 : 0x181818))
            Thumb(poster: nil, video: episode.url, radius: 6).frame(width: width - 4, height: picture).offset(x: 2, y: 2)
            if let p, !p.watched, p.position > 5 {
                ProgressLine(fraction: p.fraction).frame(width: width - 4).offset(x: 2, y: picture - 1)
            }
            Text(L("EPISODE \(episode.number)", "СЕРИЯ \(episode.number)")).font(BC.font(11)).tracking(0.5)
                .foregroundStyle(BC.grey).offset(x: 12, y: picture + 12)
            if p?.watched == true || next {
                ZStack {
                    Circle().fill(Color(hex: p?.watched == true ? 0x20c765 : 0xf6cc09))
                    if p?.watched == true { Image(systemName: "checkmark").font(.system(size: 7, weight: .bold)).foregroundStyle(.white) }
                }.frame(width: 12, height: 12).offset(x: width - 24, y: picture + 12)
            }
            if !episode.title.isEmpty {
                Text(episode.title).font(BC.font(13)).foregroundStyle(.white).lineLimit(1)
                    .frame(width: width - 24, alignment: .leading).offset(x: 12, y: picture + 32)
            }
        }
        .frame(width: width, height: picture + (episode.title.isEmpty ? 38 : 62))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hover = $0 }
        .onTapGesture { app.play(Playable(title: title, episode: episode)) }
        .contextMenu {
            Button(L("Play from the beginning", "Смотреть с начала")) { app.play(Playable(title: title, episode: episode), fromStart: true) }
            Button(L("Mark as watched", "Отметить просмотренной")) { library.setWatched([episode.id], true) }
            Button(L("Mark as not watched", "Отметить непросмотренной")) { library.setWatched([episode.id], false) }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }
}

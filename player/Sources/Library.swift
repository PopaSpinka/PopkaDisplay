import Foundation
import CoreServices

/// A film in the library: a movie (one file) or a series (seasons of episodes).
struct Episode: Identifiable, Hashable {
    let id: String          // the file's path inside the library: the key of its watch position
    let url: URL
    let season: Int
    let number: Int
    let title: String       // empty: "Episode N"
}

struct Season: Hashable {
    let number: Int
    let episodes: [Episode]
}

struct Title: Identifiable, Hashable {
    enum Kind { case movie, series }
    let id: String          // the movie's file or the series' folder (or name), inside the library
    let kind: Kind
    let name: String
    let poster: URL?        // poster.jpg / poster.png (or <name>.jpg next to a movie file); nil: a frame of the video
    let file: URL?          // movies
    let seasons: [Season]   // series
    var episodes: [Episode] { seasons.flatMap(\.episodes) }
    /// The video to take a poster frame from when there is no poster file.
    var frameSource: URL? { file ?? episodes.first?.url }
}

/// What has been watched: the position in each file, kept in Application Support (progress.json).
struct Progress: Codable, Equatable {
    var position: Double     // seconds
    var duration: Double
    var watched: Bool
    var updated: Date
    var fraction: Double { duration > 0 ? min(1, position / duration) : 0 }
}

/// Something to play: a movie, or an episode of a series.
struct Playable: Equatable {
    let title: Title
    let episode: Episode?
    var url: URL { episode?.url ?? title.file! }
    var key: String { episode?.id ?? title.id }
}

/// The library folder: Movies/ and Series/ inside it (created on first run with a README). Scanned on start, when the
/// folder changes (FSEvents) and on request.
@MainActor
final class Library: ObservableObject {
    nonisolated static let playable: Set<String> = ["mp4", "m4v", "mov"]
    nonisolated static let unsupported: Set<String> = ["mkv", "avi", "webm", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "divx", "ogv", "rmvb", "3gp"]

    @Published private(set) var root: URL
    @Published private(set) var titles: [Title] = []
    /// Video files left out (MKV and the like): AVFoundation cannot play them.
    @Published private(set) var skipped: [String] = []
    @Published private(set) var progress: [String: Progress] = [:]
    @Published private(set) var scanned = false

    private var stream: FSEventStreamRef?
    private var scanTask: Task<Void, Never>?
    private let progressURL: URL

    static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/PopkaTV", isDirectory: true)
    }

    init() {
        let path = UserDefaults.standard.string(forKey: "libraryPath")
        root = path.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Library.defaultRoot
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.popka.popkatv.local", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        progressURL = support.appendingPathComponent("progress.json")
        if let data = try? Data(contentsOf: progressURL),
           let saved = try? JSONDecoder().decode([String: Progress].self, from: data) { progress = saved }
    }

    func start() {
        Library.prepare(root)
        watch()
        rescan()
    }

    func choose(_ url: URL) {
        root = url.standardizedFileURL
        UserDefaults.standard.set(root.path, forKey: "libraryPath")
        Library.prepare(root)
        titles = []; scanned = false
        watch()
        rescan()
    }

    func rescan() {
        scanTask?.cancel()
        let root = root
        scanTask = Task.detached(priority: .userInitiated) {
            let (titles, skipped) = Library.scan(root)
            await MainActor.run {
                guard self.root == root else { return }
                self.titles = titles; self.skipped = skipped; self.scanned = true
                debugLog("library: \(titles.filter { $0.kind == .movie }.count) movies, \(titles.filter { $0.kind == .series }.count) series, \(skipped.count) skipped")
            }
        }
    }

    // MARK: watch positions

    func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path, base = root.standardizedFileURL.path + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    func save(_ key: String, position: Double, duration: Double, watched: Bool? = nil) {
        guard duration > 0 else { return }
        var p = progress[key] ?? Progress(position: 0, duration: duration, watched: false, updated: Date())
        p.position = position; p.duration = duration; p.updated = Date()
        // The end credits count: from 95 % on, the film is watched and starts again from the beginning next time.
        if let watched { p.watched = watched } else if position >= duration * 0.95 { p.watched = true }
        if p.watched && watched == nil && position < duration * 0.95 && position > 30 { p.watched = false }
        progress[key] = p
        persist()
    }

    func setWatched(_ keys: [String], _ watched: Bool) {
        for key in keys {
            var p = progress[key] ?? Progress(position: 0, duration: 0, watched: false, updated: Date())
            p.watched = watched; p.position = 0; p.updated = Date()
            progress[key] = p
        }
        persist()
    }

    private func persist() {
        let data = try? JSONEncoder().encode(progress)
        let url = progressURL
        Task.detached(priority: .utility) { try? data?.write(to: url, options: .atomic) }
    }

    /// Where to start a file: the saved place, unless it was watched to the end or barely begun.
    func resumePosition(_ key: String) -> Double {
        guard let p = progress[key], !p.watched, p.position > 5, p.duration - p.position > 20 else { return 0 }
        return p.position
    }

    /// The episode to play when the series is chosen: the one in progress, else the one after the last watched.
    func nextEpisode(_ title: Title) -> Episode? {
        let all = title.episodes
        guard !all.isEmpty else { return nil }
        let touched = all.enumerated().compactMap { i, e in progress[e.id].map { (i, $0) } }
        guard let (i, last) = touched.max(by: { $0.1.updated < $1.1.updated }) else { return all.first }
        if !last.watched { return all[i] }
        return i + 1 < all.count ? all[i + 1] : nil
    }

    func neighbour(_ title: Title, of episode: Episode, _ step: Int) -> Episode? {
        let all = title.episodes
        guard let i = all.firstIndex(of: episode), all.indices.contains(i + step) else { return nil }
        return all[i + step]
    }

    /// «Continue watching»: movies begun and not finished, series with an episode in progress or a next one — the most
    /// recent first.
    var continuing: [(playable: Playable, progress: Progress?, updated: Date)] {
        var out: [(Playable, Progress?, Date)] = []
        for t in titles {
            switch t.kind {
            case .movie:
                if let p = progress[t.id], !p.watched, p.position > 5 { out.append((Playable(title: t, episode: nil), p, p.updated)) }
            case .series:
                let touched = t.episodes.compactMap { e in progress[e.id].map { (e, $0) } }
                guard let (_, last) = touched.max(by: { $0.1.updated < $1.1.updated }),
                      let next = nextEpisode(t) else { continue }
                let p = progress[next.id]
                out.append((Playable(title: t, episode: next), p?.watched == true ? nil : p, last.updated))
            }
        }
        return out.sorted { $0.2 > $1.2 }
    }

    // MARK: the folder

    /// First run: the folder with Movies/, Series/ and a short README.
    nonisolated static func prepare(_ root: URL) {
        let fm = FileManager.default
        for sub in ["Movies", "Series"] {
            try? fm.createDirectory(at: root.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        let readme = root.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readme.path) {
            try? Library.readme.write(to: readme, atomically: true, encoding: .utf8)
        }
    }

    nonisolated static let readme = """
    PopkaTV library
    ===============

    Movies/   one file per movie, or one folder per movie:
                Movies/Sample Movie.mp4
                Movies/Sample Movie/Sample Movie.mp4 + poster.jpg
    Series/   a folder per series, a folder per season:
                Series/Sample Series/Season 1/Episode 1.mp4
                Series/Sample Series/poster.jpg
              or files named with the season and episode:
                Series/Sample Series S01E02.mp4

    Formats: whatever macOS plays itself — .mp4, .m4v, .mov (H.264, HEVC).
    MKV, AVI, WebM are not supported: remux them to .mp4 first.
    Posters: poster.jpg or poster.png next to the film; without one, a frame of the video is used.

    ---

    Библиотека PopkaTV: фильмы — в Movies/ (файл или папка на фильм), сериалы — в Series/ (папка сериала, в ней —
    папки сезонов, или файлы с S01E02 в имени). Форматы — .mp4, .m4v, .mov (H.264, HEVC); MKV не поддерживается.
    Постер — poster.jpg или poster.png рядом с фильмом, иначе — кадр из видео.
    """

    private func watch() {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let library = Unmanaged<Library>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { library.rescan() } }
        }
        guard let s = FSEventStreamCreate(nil, callback, &context, [root.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    // MARK: scanning

    private struct Found { let url: URL; let name: String; let ext: String }

    nonisolated static func scan(_ root: URL) -> ([Title], [String]) {
        var titles: [Title] = []
        var skipped: [String] = []
        var flat: [String: [(URL, Int, Int, String)]] = [:]     // show → (file, season, episode, rest of the name)
        var flatNames: [String: String] = [:]
        let fm = FileManager.default
        func list(_ dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        func isDir(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
        func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        func key(_ u: URL) -> String {
            let path = u.standardizedFileURL.path, base = root.standardizedFileURL.path + "/"
            return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
        }
        func ext(_ u: URL) -> String { u.pathExtension.lowercased() }
        func poster(in dir: URL, named: [String]) -> URL? {
            for n in named { for e in ["jpg", "jpeg", "png"] {
                let u = dir.appendingPathComponent(n + "." + e)
                if fm.fileExists(atPath: u.path) { return u }
            } }
            return nil
        }
        func note(_ u: URL) { if unsupported.contains(ext(u)) { skipped.append(key(u)) } }
        func addFlat(_ u: URL) -> Bool {
            guard let m = episodeCode(u.deletingPathExtension().lastPathComponent) else { return false }
            let show = m.show.isEmpty ? "Series" : m.show
            let k = show.lowercased()
            flat[k, default: []].append((u, m.season, m.episode, m.rest))
            flatNames[k] = flatNames[k] ?? show
            return true
        }

        // Movies/: a file, or a folder per movie (its largest video).
        for u in list(root.appendingPathComponent("Movies")) {
            if isDir(u) {
                let videos = list(u).filter { !isDir($0) && playable.contains(ext($0)) }
                list(u).forEach(note)
                guard let file = videos.max(by: { size($0) < size($1) }) else { continue }
                titles.append(Title(id: key(file), kind: .movie, name: cleanName(u.lastPathComponent), poster: poster(in: u, named: ["poster", "folder", "cover"]),
                                    file: file, seasons: []))
            } else if playable.contains(ext(u)) {
                if addFlat(u) { continue }
                let base = u.deletingPathExtension().lastPathComponent
                titles.append(Title(id: key(u), kind: .movie, name: cleanName(base),
                                    poster: poster(in: u.deletingLastPathComponent(), named: [base, base + "-poster", base + ".poster"]),
                                    file: u, seasons: []))
            } else { note(u) }
        }

        // Series/: a folder per series — season folders or files right in it; or flat files with S01E02 in the name.
        for u in list(root.appendingPathComponent("Series")) {
            if !isDir(u) {
                if playable.contains(ext(u)) {
                    if !addFlat(u) {   // no S01E02: a movie that landed here
                        titles.append(Title(id: key(u), kind: .movie, name: cleanName(u.deletingPathExtension().lastPathComponent),
                                            poster: nil, file: u, seasons: []))
                    }
                } else { note(u) }
                continue
            }
            var seasons: [Int: [(URL, Int, String)]] = [:]
            var order = 0
            func take(_ file: URL, season fallback: Int, position: Int) {
                let base = file.deletingPathExtension().lastPathComponent
                if let m = episodeCode(base) {
                    seasons[fallback > 0 ? fallback : m.season, default: []].append((file, m.episode, m.rest))
                } else {
                    let n = leadingNumber(base) ?? episodeWord(base) ?? position
                    seasons[max(1, fallback), default: []].append((file, n, cleanName(stripNumber(base))))
                }
            }
            var loose = 0
            for item in list(u) {
                if isDir(item) {
                    order += 1
                    let s = seasonNumber(item.lastPathComponent) ?? order
                    var n = 0
                    for f in list(item) {
                        if !isDir(f) && playable.contains(ext(f)) { n += 1; take(f, season: s, position: n) } else { note(f) }
                    }
                } else if playable.contains(ext(item)) {
                    loose += 1; take(item, season: 0, position: loose)
                } else { note(item) }
            }
            let built = seasons.keys.sorted().map { s in
                Season(number: s, episodes: seasons[s]!.sorted { $0.1 < $1.1 }.map {
                    Episode(id: key($0.0), url: $0.0, season: s, number: $0.1, title: $0.2)
                })
            }
            guard !built.isEmpty else { continue }
            titles.append(Title(id: key(u), kind: .series, name: cleanName(u.lastPathComponent),
                                poster: poster(in: u, named: ["poster", "folder", "cover"]), file: nil, seasons: built))
        }
        for (k, files) in flat {
            let bySeason = Dictionary(grouping: files) { $0.1 }
            let seasons = bySeason.keys.sorted().map { s in
                Season(number: s, episodes: bySeason[s]!.sorted { $0.2 < $1.2 }.map {
                    Episode(id: key($0.0), url: $0.0, season: s, number: $0.2, title: $0.3)
                })
            }
            let name = flatNames[k] ?? k
            let dir = files[0].0.deletingLastPathComponent()
            titles.append(Title(id: "flat:" + key(dir) + "/" + k, kind: .series, name: name,
                                poster: poster(in: dir, named: [name, name + "-poster"]), file: nil, seasons: seasons))
        }
        titles.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (titles, skipped.sorted())
    }

    /// «Show Name S01E02 Title», «show.name.s1e2», «Show 1x02»: the show, season, episode and what follows.
    nonisolated static func episodeCode(_ name: String) -> (show: String, season: Int, episode: Int, rest: String)? {
        let patterns = [#"(?i)^(.*?)[\s._-]*s(\d{1,2})[\s._-]*e(\d{1,3})(.*)$"#, #"(?i)^(.*?)[\s._-]+(\d{1,2})x(\d{1,3})(.*)$"#]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { continue }
            func g(_ i: Int) -> String { Range(m.range(at: i), in: name).map { String(name[$0]) } ?? "" }
            guard let s = Int(g(2)), let e = Int(g(3)) else { continue }
            return (cleanName(g(1)), s, e, cleanName(g(4)))
        }
        return nil
    }

    /// «Season 2», «Сезон 2», «S02», «2» → 2.
    nonisolated static func seasonNumber(_ name: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: #"(\d{1,3})"#),
              let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let r = Range(m.range(at: 1), in: name) else { return nil }
        return Int(name[r])
    }

    nonisolated static func leadingNumber(_ name: String) -> Int? {
        let digits = name.prefix { $0.isNumber }
        return digits.isEmpty || digits.count > 3 ? nil : Int(digits)
    }

    /// «Episode 3», «Серия 3», «E03», «Ep 3» → 3.
    nonisolated static func episodeWord(_ name: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: #"(?i)(?:episode|серия|ep|e)[\s._-]*(\d{1,3})"#),
              let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let r = Range(m.range(at: 1), in: name) else { return nil }
        return Int(name[r])
    }

    /// The title left after the number: «03 - The Bridge» → «The Bridge»; «Episode 3» → «».
    nonisolated static func stripNumber(_ name: String) -> String {
        var s = name
        if let re = try? NSRegularExpression(pattern: #"(?i)^\s*(?:(?:episode|серия|ep|e)[\s._-]*)?\d{1,3}\b[\s._-]*"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        return s
    }

    /// «The.Sample_Movie» → «The Sample Movie»; separators and brackets of release names trimmed.
    nonisolated static func cleanName(_ name: String) -> String {
        var s = name
        if !s.contains(" ") { s = s.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ") }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " -_.·–—"))
    }
}

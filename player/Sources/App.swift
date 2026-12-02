import SwiftUI
import AppKit

/// PopkaTV: a local film player. Films and series from a folder on this Mac; on PopkaDisplay's screens (the Raspberry
/// Pi's monitor, the tablet) by a button, the sound staying here. One window; full screen — F, ⌃⌘F or a double click.
@main
struct PopkaTVApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app = AppModel()
    init() { Fonts.register() }
    var body: some Scene {
        Window("PopkaTV", id: "main") {
            RootView(app: app, library: app.library, player: app.player)
                .preferredColorScheme(.dark)
                .frame(minWidth: 720, minHeight: 440)
                .onAppear { app.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(width: 1280, height: 720)
        .windowResizability(.contentMinSize)
        .commands { AppCommands(app: app) }
    }
}

struct AppCommands: Commands {
    @ObservedObject var app: AppModel
    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appSettings) {
            Button(L("Settings…", "Настройки…")) { app.go(.settings) }.keyboardShortcut(",")
        }
        CommandGroup(after: .appSettings) {
            Button(L("Choose Library Folder…", "Выбрать папку библиотеки…")) { app.chooseFolder() }
            Button(L("Show Library in Finder", "Показать библиотеку в Finder")) { NSWorkspace.shared.open(app.library.root) }
            Button(L("Rescan Library", "Обновить библиотеку")) { app.library.rescan() }.keyboardShortcut("r")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

enum Page: Equatable { case home, details(String), settings }
enum Filter: String { case all, movies, series }

@MainActor
final class AppModel: ObservableObject {
    @Published var page: Page = .home
    @Published var filter: Filter = .all
    @Published var licences = false
    @Published var language: String {
        didSet {
            UserDefaults.standard.set(language, forKey: "language")
            Lang.russian = language == "ru"
            player.cast.filmChanged()
        }
    }
    let library = Library()
    let player: PlayerModel
    private var trail: [Page] = []
    private var started = false

    init() {
        let saved = UserDefaults.standard.string(forKey: "language") == "ru" ? "ru" : "en"
        Lang.russian = saved == "ru"
        language = saved
        player = PlayerModel(library: library)
    }

    func start() {
        guard !started else { return }
        started = true
        library.start()
        KeyControl.shared.install(self)
        #if DEBUG
        installDebugHooks()
        #endif
    }

    func go(_ next: Page) {
        guard next != page else { return }
        trail.append(page); page = next
    }
    func back() { page = trail.popLast() ?? .home }
    func home() { trail.removeAll(); page = .home }

    func title(_ id: String) -> Title? { library.titles.first { $0.id == id } }

    /// A card: a movie plays (from where it was left), a series opens its page.
    func choose(_ t: Title) {
        if t.kind == .movie { play(Playable(title: t, episode: nil)) } else { go(.details(t.id)) }
    }

    func play(_ p: Playable, fromStart: Bool = false) { player.open(p, fromStart: fromStart) }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = L("Choose", "Выбрать")
        panel.message = L("The folder for PopkaTV: Movies and Series will be inside.", "Папка для PopkaTV: в ней будут Movies и Series.")
        panel.directoryURL = library.root
        if panel.runModal() == .OK, let url = panel.url { home(); library.choose(url) }
    }

    #if DEBUG
    /// Debug builds: driven without the mouse — player/tools/poke (README, «For developers»).
    private func installDebugHooks() {
        DistributedNotificationCenter.default().addObserver(forName: .init("com.popka.popkatv.local.debug"), object: nil, queue: .main) { [weak self] note in
            let words = (note.object as? String ?? "").split(separator: " ", maxSplits: 1).map(String.init)
            MainActor.assumeIsolated { self?.debug(words.first ?? "", words.count > 1 ? words[1] : "") }
        }
    }
    private func debug(_ verb: String, _ arg: String) {
        debugLog("poke \(verb) \(arg)")
        switch verb {
        case "home": player.close(); home(); filter = Filter(rawValue: arg) ?? .all
        case "settings": go(.settings)
        case "lang": language = arg == "ru" ? "ru" : "en"
        case "details": if let t = library.titles.first(where: { $0.name == arg }) { go(.details(t.id)) }
        case "play":   // «Name» or «Name|S|E»
            let parts = arg.split(separator: "|").map(String.init)
            guard let t = library.titles.first(where: { $0.name == parts[0] }) else { return }
            let e = parts.count == 3 ? t.episodes.first { $0.season == Int(parts[1]) && $0.number == Int(parts[2]) } : nil
            play(Playable(title: t, episode: t.kind == .series ? (e ?? library.nextEpisode(t)) : nil))
        case "playpause": player.togglePlay()
        case "seek": player.seek(to: Double(arg) ?? 0)
        case "step": player.step(Double(arg) ?? 10)
        case "next": player.switchEpisode(1)
        case "previous": player.switchEpisode(-1)
        case "close": player.close()
        case "rescan": library.rescan()
        case "where":   // lip-sync checks: the film's place against the wall clock (NTP; the Pi's journal uses it too)
            let item = player.player.currentTime().seconds
            debugLog(String(format: "where: wall %.3f item %.3f rate %.0f", Date().timeIntervalSince1970, item, player.player.rate))
        default: break
        }
    }
    #endif
}

struct RootView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    @ObservedObject var player: PlayerModel
    var body: some View {
        GeometryReader { viewport in
            let scene = BCScene(viewport: viewport.size)
            ZStack {
                BC.background.ignoresSafeArea()
                ZStack(alignment: .topLeading) {
                    Group {
                        switch app.page {
                        case .home: HomeView(app: app, library: library)
                        case .details(let id):
                            if let t = app.title(id) { DetailsView(app: app, library: library, title: t) }
                            else { HomeView(app: app, library: library) }
                        case .settings: SettingsView(app: app, library: library, cast: player.cast)
                        }
                    }.transition(.opacity)
                    Header(app: app)
                }
                .environment(\.bcScene, scene)
                .frame(width: scene.width, height: scene.height)
                .scaleEffect(scene.scale)
                .frame(width: viewport.size.width, height: viewport.size.height)
                .animation(.easeInOut(duration: 0.25), value: app.page)
                if player.current != nil {
                    PlayerView(model: player, cast: player.cast).environment(\.bcScene, scene)
                        .frame(width: viewport.size.width, height: viewport.size.height)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: player.current == nil)
        }
        .ignoresSafeArea()
        .focusEffectDisabled()
        .id(app.language)
        .sheet(isPresented: $app.licences) { LicenceSheet() }
    }
}

/// The header pills: Home (or Back), the library's sections; Settings on the right.
struct Header: View {
    @ObservedObject var app: AppModel
    @Environment(\.bcScene) private var scene
    var body: some View {
        GlassEffectContainer(spacing: 15 * BC.k) {
            HStack(spacing: 15 * BC.k) {
                if app.page == .home {
                    BCGlassButton(icon: "home", label: L("Home", "Главная")) { app.home(); app.filter = .all }
                    BCTextPill(text: L("All", "Всё"), chosen: app.filter == .all) { app.filter = .all }
                    BCTextPill(text: L("Movies", "Фильмы"), chosen: app.filter == .movies) { app.filter = .movies }
                    BCTextPill(text: L("Series", "Сериалы"), chosen: app.filter == .series) { app.filter = .series }
                } else {
                    BCGlassButton(icon: "back", label: L("Back", "Назад")) { app.back() }
                }
                Spacer(minLength: 0)
                if app.page != .settings {
                    BCGlassButton(icon: "settings", label: L("Settings", "Настройки")) { app.go(.settings) }
                }
            }
            .frame(width: scene.inner, height: BC.pill)
        }
        .offset(x: BC.gutter, y: BC.headerY)
    }
}

struct LicenceSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            ScrollView { Text(Fonts.licences()).font(.footnote).textSelection(.enabled).padding(24).frame(maxWidth: .infinity, alignment: .leading) }
            Divider()
            HStack { Spacer(); Button(L("Done", "Готово")) { dismiss() }.keyboardShortcut(.defaultAction) }.padding(12)
        }.frame(width: 640, height: 520)
    }
}

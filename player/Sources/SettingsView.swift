import SwiftUI
import AppKit

struct SettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var library: Library
    @ObservedObject var cast: CastLink
    @Environment(\.bcScene) private var scene
    private let width: CGFloat = 728
    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L("Settings", "Настройки")).font(BC.font(26, bold: true)).foregroundStyle(.white).padding(.bottom, 18)
                VStack(spacing: 1) {
                    row(L("Library folder", "Папка библиотеки"), library.root.path) {
                        CapsuleButton(text: L("Show", "Показать")) { NSWorkspace.shared.open(library.root) }
                        CapsuleButton(text: L("Choose…", "Выбрать…")) { app.chooseFolder() }
                    }
                    row(L("Library", "Библиотека"), libraryText) {
                        CapsuleButton(text: L("Rescan", "Обновить")) { library.rescan() }
                    }
                    row(L("Language", "Язык"), L("The language of PopkaTV.", "Язык PopkaTV.")) {
                        choice("English", app.language == "en") { app.language = "en" }
                        choice("Русский", app.language == "ru") { app.language = "ru" }
                    }
                    row(L("PopkaDisplay screens", "Экраны PopkaDisplay"), screensText) { EmptyView() }
                    row("PopkaTV 1.0.0", L("Fonts: Noto Sans, Liberation Sans.", "Шрифты: Noto Sans, Liberation Sans.")) {
                        CapsuleButton(text: L("Licences", "Лицензии")) { app.licences = true }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 16))
                if !library.skipped.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("Not supported (AVFoundation cannot play these; remux to MP4):", "Не поддерживаются (AVFoundation их не играет; перепакуйте в MP4):"))
                            .font(BC.font(13, bold: true)).foregroundStyle(Color(hex: 0xffb3a8))
                        ForEach(library.skipped.prefix(12), id: \.self) { Text($0).font(BC.font(12)).foregroundStyle(BC.grey).lineLimit(1) }
                        if library.skipped.count > 12 { Text("…").foregroundStyle(BC.grey) }
                    }.padding(.top, 18)
                }
            }
            .frame(width: width, alignment: .leading)
            .padding(.top, BC.top).padding(.bottom, 30)
            .frame(width: scene.width)
        }
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
        .frame(width: scene.width, height: scene.height)
    }

    private var libraryText: String {
        let m = library.titles.filter { $0.kind == .movie }.count, s = library.titles.filter { $0.kind == .series }.count
        var text = plural(m, "movie", "movies", "фильм", "фильма", "фильмов") + ", " + plural(s, "series", "series", "сериал", "сериала", "сериалов")
        if !library.skipped.isEmpty {
            text += L("; files skipped: \(library.skipped.count) (MKV and the like are not supported)",
                      "; пропущено файлов: \(library.skipped.count) (MKV и подобные не поддерживаются)")
        }
        return text + L(". MP4, M4V, MOV — H.264, HEVC.", ". MP4, M4V, MOV — H.264, HEVC.")
    }

    private var screensText: String {
        if cast.screens.isEmpty {
            return L("None now. With PopkaDisplay running on this Mac, the TV and Tablet buttons appear in the player.",
                     "Сейчас нет. Когда на этом Mac запущена PopkaDisplay, в плеере появляются кнопки «ТВ» и «Планшет».")
        }
        return L("Available: ", "Доступны: ") + cast.screens.map { CastLink.title($0.id) }.joined(separator: ", ")
            + L(". The picture goes there, the sound stays on the Mac.", ". Картинка — туда, звук остаётся на Mac.")
    }

    private func row<Trailing: View>(_ title: String, _ text: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(BC.font(16, bold: true)).foregroundStyle(.white)
                Text(text).font(BC.font(13)).foregroundStyle(BC.grey).lineLimit(3).textSelection(.enabled)
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .frame(width: width, alignment: .leading).frame(minHeight: 72)
        .background(Color(hex: 0x181818))
    }

    private func choice(_ text: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(BC.font(13, bold: true)).foregroundStyle(on ? Color.black : Color.white)
                .padding(.horizontal, 16).frame(height: 32)
                .background(on ? Color.white : Color(hex: 0x262626), in: .capsule)
                .contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

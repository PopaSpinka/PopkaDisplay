import SwiftUI

// The calm look of the PopkaTV receiver: a 1280×720 logical scene, dark, posters in whole columns, Liquid Glass pills
// in the header. Sizes are logical; the scene is scaled to the window (BCScene).
enum BC {
    static let width: CGFloat = 1280, height: CGFloat = 720
    static let top: CGFloat = 109.84
    static let pill: CGFloat = 56 * 0.8, k: CGFloat = pill / 44
    static let headerY: CGFloat = 57.84 - pill / 2
    static let gutter: CGFloat = headerY
    static let posterWidth: CGFloat = 174.44, posterHeight: CGFloat = 261.66, gap: CGFloat = 18
    static let detailPoster = CGSize(width: 210, height: 315), detailList: CGFloat = 250
    static let episodeGap: CGFloat = 10, episodeWidth: CGFloat = 170
    static let background = Color(hex: 0x0f0f0f)
    static let grey = Color(hex: 0xa3a3a3)
    static func font(_ size: CGFloat, bold: Bool = false) -> Font { .custom(bold ? "NotoSans-Medium" : "NotoSans-Regular", fixedSize: size) }
    static func headerFont(_ size: CGFloat = 13) -> Font { .custom("LiberationSans-Bold", fixedSize: size) }
}

/// The 1280-wide scene fitted to the window: width — whole poster columns (six in a 16:9 window), height — the whole
/// window. Posters keep one size: the landscape width-fit scale.
struct BCScene: Equatable {
    static let reference = BCScene(width: BC.width, height: BC.height, columns: 6, scale: 1)
    let width: CGFloat, height: CGFloat, columns: Int, scale: CGFloat
    private init(width: CGFloat, height: CGFloat, columns: Int, scale: CGFloat) {
        self.width = width; self.height = height; self.columns = columns; self.scale = scale
    }
    init(viewport: CGSize) {
        guard viewport.width > 0, viewport.height > 0 else { self = .reference; return }
        let base = max(viewport.width, viewport.height) / BC.width
        let logical = viewport.width / base
        let columns = max(2, min(8, Int(((logical - 2 * BC.gutter + BC.gap) / (BC.posterWidth + BC.gap)).rounded())))
        let width = 2 * BC.gutter + CGFloat(columns) * BC.posterWidth + CGFloat(columns - 1) * BC.gap
        let scale = viewport.width / width
        self.init(width: width, height: viewport.height / scale, columns: columns, scale: scale)
    }
    var inner: CGFloat { width - 2 * BC.gutter }
}

private struct BCSceneKey: EnvironmentKey { static let defaultValue = BCScene.reference }
extension EnvironmentValues {
    var bcScene: BCScene { get { self[BCSceneKey.self] } set { self[BCSceneKey.self] = newValue } }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 255) / 255,
                  green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, opacity: alpha)
    }
}

struct BCIcon: View {
    let name: String
    var size: CGFloat = 20
    var body: some View { Image(name).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true) }
}

/// A header-size Liquid Glass circle with one of the icons.
struct BCGlassButton: View {
    let icon: String
    let label: String
    var size: CGFloat = BC.pill
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(icon).resizable().scaledToFit().frame(width: size * 20 / 44, height: size * 20 / 44)
                .frame(width: size, height: size).contentShape(Circle())
        }.buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
            .foregroundStyle(.white).help(label).accessibilityLabel(label)
    }
}

/// A header text pill: Liquid Glass, white when chosen.
struct BCTextPill: View {
    let text: String
    var chosen = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text.uppercased()).font(BC.headerFont(13 * BC.k)).tracking(0.5 * BC.k)
                .foregroundStyle(chosen ? Color.white : BC.grey).lineLimit(1)
                .padding(.horizontal, 16 * BC.k).frame(height: BC.pill).contentShape(Capsule())
        }.buttonStyle(.plain).glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The waiting dots.
struct BCDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20)) { time in
            HStack(spacing: 7) {
                ForEach(0..<3) { i in
                    Circle().fill(.white).frame(width: 6, height: 6)
                        .opacity(0.25 + 0.75 * (1 + sin(time.date.timeIntervalSinceReferenceDate * 5 - Double(i))) / 2)
                }
            }
        }.allowsHitTesting(false).accessibilityLabel(L("Loading", "Загрузка"))
    }
}

/// The small «MOVIE» / «SERIES» badge in a poster's corner.
struct KindBadge: View {
    let series: Bool
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Color(hex: series ? 0xf2b45c : 0x5ec3e8)).frame(width: 6, height: 6)
            Text(series ? L("SERIES", "СЕРИАЛ") : L("MOVIE", "ФИЛЬМ")).font(BC.font(10, bold: true)).tracking(0.5)
                .foregroundStyle(Color(hex: series ? 0xf8e2bf : 0xcfeefb))
        }
        .padding(.horizontal, 8).frame(height: 18)
        .background(Color(hex: 0x0f0f0f, alpha: 0.63), in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.13), lineWidth: 1))
    }
}

/// The red line of how much has been watched.
struct ProgressLine: View {
    let fraction: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(.white.opacity(0.18))
                Rectangle().fill(Color(hex: 0xe50914)).frame(width: g.size.width * max(0, min(1, fraction)))
            }
        }.frame(height: 3)
    }
}

/// A plain capsule button of the pages (Play, Choose…).
struct CapsuleButton: View {
    let text: String
    var icon: String? = nil
    var prominent = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).font(.system(size: 13, weight: .semibold)) }
                Text(text).font(BC.font(14, bold: true)).lineLimit(1)
            }
            .foregroundStyle(prominent ? Color.black : Color.white)
            .padding(.horizontal, 20).frame(height: 40)
            .background(prominent ? Color.white : Color(hex: 0x1f1f1f), in: .capsule)
            .overlay(Capsule().strokeBorder(prominent ? .clear : Color(hex: 0x3a3a3a), lineWidth: 1))
            .contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

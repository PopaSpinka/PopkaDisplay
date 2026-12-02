import AppKit
import CoreText
import IOKit.pwr_mgt

// MARK: language

/// The interface language: English by default, Russian by choice (Settings → Language, UserDefaults `language`).
enum Lang {
    nonisolated(unsafe) static var russian = UserDefaults.standard.string(forKey: "language") == "ru"
}

/// One string in both languages, right where it is used.
func L(_ en: String, _ ru: String) -> String { Lang.russian ? ru : en }

/// «1 episode / 2 episodes», «1 серия / 2 серии / 5 серий».
func plural(_ n: Int, _ en1: String, _ enMany: String, _ ru1: String, _ ru2: String, _ ru5: String) -> String {
    if !Lang.russian { return "\(n) " + (n == 1 ? en1 : enMany) }
    let d = n % 10, h = n % 100
    let word = d == 1 && h != 11 ? ru1 : (2...4).contains(d) && !(12...14).contains(h) ? ru2 : ru5
    return "\(n) \(word)"
}

// MARK: clock

/// The Mac's monotonic clock in milliseconds (mach_absolute_time): the one PopkaDisplay's hub and CoreMedia's host
/// clock use.
func machMs() -> Double {
    struct Base { nonisolated(unsafe) static var info: mach_timebase_info_data_t = { var i = mach_timebase_info_data_t(); mach_timebase_info(&i); return i }() }
    return Double(mach_absolute_time()) * Double(Base.info.numer) / Double(Base.info.denom) / 1e6
}

// MARK: debug log

#if DEBUG
/// Debug builds only: what casting does, appended to ~/Library/Caches/com.popka.popkatv.local/player.log. File names
/// and paths of the library never go in.
final class Log: @unchecked Sendable {
    static let shared = Log()
    private let queue = DispatchQueue(label: "popkatv.log")
    let url: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let folder = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.popka.popkatv.local")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("player.log")
    }()
    private let started = machMs()
    func note(_ line: String) {
        let stamp = String(format: "%9.3f ", (machMs() - started) / 1000)
        queue.async { [url] in
            guard let url, let data = (stamp + line + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(data); try? handle.close() }
            else { try? data.write(to: url) }
        }
    }
}
#endif

@inline(__always) func debugLog(_ line: @autoclosure () -> String) {
    #if DEBUG
    Log.shared.note(line())
    #endif
}

// MARK: system

/// While a film plays, the display does not sleep.
@MainActor
final class Wakefulness {
    static let shared = Wakefulness()
    private var assertion: IOPMAssertionID = 0
    private var held = false
    func film(_ playing: Bool) {
        guard playing != held else { return }
        held = playing
        if playing {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "PopkaTV: playing a film" as CFString, &assertion)
        } else if assertion != 0 {
            IOPMAssertionRelease(assertion); assertion = 0
        }
    }
}

/// The interface fonts (Liberation Sans, Noto Sans; licences in Settings), registered for this process only.
enum Fonts {
    static func register() {
        for url in Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? [] {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
    static func licences() -> String {
        ["Noto-LICENSE", "Liberation-LICENSE"].compactMap { name in
            Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "Fonts").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                .map { (name.hasPrefix("Noto") ? "Noto Sans — Apache License 2.0\n\n" : "Liberation Sans — SIL Open Font License 1.1\n\n") + $0 }
        }.joined(separator: "\n\n────────────────\n\n")
    }
}

extension NSWindow {
    static var main: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true } ?? NSApp.keyWindow }
}

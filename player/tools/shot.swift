// The window of a running PopkaTV build as a PNG (no shadow): player/tools/shot FILE.png [PID]
import AppKit
let args = CommandLine.arguments
guard args.count > 1 else { print("shot FILE.png [PID]"); exit(2) }
let pid = args.count > 2 ? Int32(args[2])! : NSWorkspace.shared.runningApplications
    .first { $0.bundleIdentifier == "com.popka.popkatv.local" }?.processIdentifier ?? 0
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
func area(_ w: [String: Any]) -> Double {
    let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
    return (b["Width"] ?? 0) * (b["Height"] ?? 0)
}
// The biggest window of the app at the normal level (not the menu bar strip in full screen).
guard let window = list.filter({ ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 })
        .max(by: { area($0) < area($1) }),
      let id = window[kCGWindowNumber as String] as? Int else { print("no window of \(pid)"); exit(1) }
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-o", "-l", String(id), args[1]]
try p.run(); p.waitUntilExit()
print(args[1])

// Часы Mac: mach_absolute_time в наносекундах (их же даёт захват в displayTime).
import Darwin

let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()

@inline(__always) func machToNs(_ m: UInt64) -> UInt64 { m &* UInt64(timebase.numer) / UInt64(timebase.denom) }
@inline(__always) func nsToMach(_ n: UInt64) -> UInt64 { n &* UInt64(timebase.denom) / UInt64(timebase.numer) }
@inline(__always) func nowNs() -> UInt64 { machToNs(mach_absolute_time()) }
func waitUntilNs(_ t: UInt64) { if nowNs() < t { mach_wait_until(nsToMach(t)) } }

func ms(_ a: UInt64, _ b: UInt64) -> Double { (Double(a) - Double(b)) / 1e6 }

/// медиана / 95 % / худший — строкой
func stat(_ v: [Double]) -> String {
  let s = v.sorted()
  guard !s.isEmpty else { return "—" }
  return String(format: "%6.2f / %6.2f / %6.2f", s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!)
}

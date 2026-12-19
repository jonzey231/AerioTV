import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}

// The formatter path the fast path sits in front of (PlaylistParsers).
let fmtTZ: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMddHHmmss Z"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
}()
let fmtUTC: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMddHHmmss"
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(abbreviation: "UTC")
    return f
}()
func slow(_ str: String) -> Date? {
    let s = str.trimmingCharacters(in: .whitespaces)
    if let d = fmtTZ.date(from: s) { return d }
    return fmtUTC.date(from: s)
}

// Fixed values.
check(XMLTVDateFastPath.parse("20240101120000") == Date(timeIntervalSince1970: 1_704_110_400), "utc")
check(XMLTVDateFastPath.parse("20240101120000 +0100") == Date(timeIntervalSince1970: 1_704_106_800), "plus offset")
check(XMLTVDateFastPath.parse("20240101120000 -0530") == Date(timeIntervalSince1970: 1_704_130_200), "minus offset")
check(XMLTVDateFastPath.parse("  20240229235959  ") == slow("20240229235959"), "leap day, trimmed")

// Shapes the fast path leaves to the formatters.
for s in ["", "2024010112000", "20240101120000 GMT", "20240230120000", "20241301120000",
          "18991231120000", "20240101120000+0100", "20240101246000", "2024010112000a"] {
    check(XMLTVDateFastPath.parse(s) == nil, "falls back: '\(s)'")
}

// Sweep: every fast answer equals the formatter's.
var rng = SystemRandomNumberGenerator()
var compared = 0
for _ in 0..<20_000 {
    let y = Int.random(in: 1950...2099, using: &rng)
    let mo = Int.random(in: 1...12, using: &rng)
    let d = Int.random(in: 1...31, using: &rng)
    let h = Int.random(in: 0...23, using: &rng)
    let mi = Int.random(in: 0...59, using: &rng)
    let se = Int.random(in: 0...59, using: &rng)
    var s = String(format: "%04d%02d%02d%02d%02d%02d", y, mo, d, h, mi, se)
    if Bool.random(using: &rng) {
        s += String(format: " %@%02d%02d", Bool.random(using: &rng) ? "+" : "-",
                    Int.random(in: 0...14, using: &rng), [0, 15, 30, 45].randomElement(using: &rng)!)
    }
    guard let fast = XMLTVDateFastPath.parse(s) else { continue }
    compared += 1
    if fast != slow(s) { check(false, "sweep '\(s)' fast=\(fast) slow=\(String(describing: slow(s)))"); break }
}
check(compared > 15_000, "sweep compared \(compared)")

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }

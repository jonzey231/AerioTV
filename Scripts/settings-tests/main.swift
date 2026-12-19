// Settings pure-logic tests: the Recommended Settings rules
// (DeviceRecommendations). Run with ./run.sh on a Mac.

import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL \(line): \(msg)") }
}

func eq<T: Equatable>(_ a: T, _ b: T, _ msg: String, line: Int = #line) {
    check(a == b, "\(msg): expected \(b), got \(a)", line: line)
}

typealias R = DeviceRecommendations

func ids(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> [String] {
    R.recommendations(for: p, current: s).map(\.id)
}

let defaults = DeviceLocalSettings()
let gb: Int64 = 1_073_741_824

// MARK: - Unknown signals never recommend anything

do {
    let tv = DeviceProfile(formFactor: .tv)
    eq(ids(tv, defaults), [], "nothing known: no suggestions")
    var s = defaults
    s.bufferSize = "xlarge"; s.networkTimeoutSeconds = 5; s.maxRetries = 0
    eq(ids(DeviceProfile(formFactor: .phone), s), [], "unknown network: no network suggestions even for odd values")
    var other = DeviceProfile(formFactor: .phone); other.network = .other
    eq(ids(other, s), [], "an unrecognized interface is treated as unknown")
}

// MARK: - Wired Apple TV

do {
    var tv = DeviceProfile(formFactor: .tv); tv.network = .wired
    eq(ids(tv, defaults), [], "wired TV on defaults: already recommended")
    var s = defaults; s.bufferSize = "xlarge"
    let recs = R.recommendations(for: tv, current: s)
    eq(recs.map(\.id), [R.bufferSizeID], "wired TV with Extra Large buffer")
    eq(recs.first?.currentLabel, "Extra Large", "current label")
    eq(recs.first?.recommendedLabel, "Default", "recommended label")
    eq(recs.first?.change, .bufferSize("default"), "change")
    check(recs.first?.reason.hasPrefix("This Apple TV is on wired Ethernet") == true, "reason names the device: \(recs.first?.reason ?? "")")
    s.bufferSize = "small"
    eq(ids(tv, s), [], "wired TV keeps a Small buffer")
    s = defaults; s.maxRetries = 0; s.bgRefreshEnabled = true; s.bgRefreshIntervalMins = 15
    var meteredTV = tv; meteredTV.networkIsConstrained = true
    check(!ids(meteredTV, s).contains(R.maxRetriesID), "Max Retries is never suggested on the TV (row is not shown there)")
    check(!ids(meteredTV, s).contains(R.backgroundRefreshID), "Background Refresh is never suggested on the TV")
}

// MARK: - Wi-Fi

do {
    var p = DeviceProfile(formFactor: .pad); p.network = .wifi
    eq(ids(p, defaults), [], "Wi-Fi on defaults")
    var s = defaults; s.bufferSize = "small"; s.networkTimeoutSeconds = 5; s.maxRetries = 1
    let recs = R.recommendations(for: p, current: s)
    eq(recs.map(\.id), [R.bufferSizeID, R.requestTimeoutID, R.maxRetriesID], "Wi-Fi with aggressive values, page order")
    eq(recs[0].change, .bufferSize("default"), "Small -> Default")
    eq(recs[1].change, .networkTimeout(15), "5 s -> 15 s")
    eq(recs[1].currentLabel, "5 Seconds", "timeout label")
    eq(recs[2].change, .maxRetries(3), "1 -> 3 retries")
    s = defaults; s.bufferSize = "large"
    eq(ids(p, s), [], "Wi-Fi never shrinks a Large buffer")
    var metered = p; metered.networkIsExpensive = true
    eq(R.recommendations(for: metered, current: defaults).first?.change, .bufferSize("large"), "metered Wi-Fi: Large buffer")
}

// MARK: - Cellular phone

do {
    var p = DeviceProfile(formFactor: .phone); p.network = .cellular; p.networkIsExpensive = true
    let recs = R.recommendations(for: p, current: defaults)
    eq(recs.map(\.id), [R.bufferSizeID, R.streamBufferID, R.requestTimeoutID], "cellular on defaults")
    eq(recs[0].change, .bufferSize("large"), "Large buffer")
    eq(recs[1].change, .streamBufferSeconds(2), "2 s stream buffer")
    eq(recs[1].currentLabel, "Off", "stream buffer off label")
    eq(recs[1].recommendedLabel, "2.0s", "stream buffer label")
    eq(recs[2].change, .networkTimeout(30), "30 s timeout")
    var s = defaults; s.bufferSize = "xlarge"; s.streamBufferSeconds = 3; s.networkTimeoutSeconds = 60
    eq(ids(p, s), [], "cellular never lowers what is already generous")
    s = defaults; s.bgRefreshEnabled = true; s.bgRefreshIntervalMins = 15
    check(ids(p, s).contains(R.backgroundRefreshID), "metered phone with a 15-minute refresh")
    let bg = R.recommendations(for: p, current: s).first { $0.id == R.backgroundRefreshID }
    eq(bg?.change, .bgRefreshIntervalMins(120), "2 hours")
    eq(bg?.currentLabel, "15 Minutes", "interval label")
    eq(bg?.recommendedLabel, "2 Hours", "interval label")
    s.bgRefreshType = "time"
    check(!ids(p, s).contains(R.backgroundRefreshID), "Time of Day schedule is left alone")
    s = defaults; s.bgRefreshEnabled = true; s.bgRefreshIntervalMins = 15
    var wifi = DeviceProfile(formFactor: .phone); wifi.network = .wifi
    check(!ids(wifi, s).contains(R.backgroundRefreshID), "unmetered Wi-Fi: frequent refresh is fine")
    wifi.lowPowerMode = true
    check(ids(wifi, s).contains(R.backgroundRefreshID), "Low Power Mode: slower refresh")
}

// MARK: - DVR storage

do {
    var p = DeviceProfile(formFactor: .tv)
    p.freeDiskBytes = 8 * gb
    p.localRecordingsBytes = 2 * gb
    let recs = R.recommendations(for: p, current: defaults)
    eq(recs.map(\.id), [R.dvrStorageID], "10 GB cap with 10 GB of room")
    eq(recs.first?.change, .dvrStorageCapMB(5 * 1024), "half the room, whole GB")
    check(recs.first?.reason.contains("tvOS") == true, "TV reason mentions tvOS purging")
    p.freeDiskBytes = 100 * gb
    eq(ids(p, defaults), [], "plenty of room: no change")
    p.freeDiskBytes = 1 * gb; p.localRecordingsBytes = 0
    eq(R.recommendations(for: p, current: defaults).first?.change, .dvrStorageCapMB(DVRStorageCapRules.minMB),
       "never below the 1 GB minimum")
    var s = defaults; s.dvrStorageCapMB = DVRStorageCapRules.minMB
    eq(ids(p, s), [], "already at the minimum")
    s = defaults; s.dvrVisible = false
    eq(ids(p, s), [], "hidden DVR page (Child): nothing")
    p.freeDiskBytes = nil
    eq(ids(p, defaults), [], "free space unknown: nothing")
}

// MARK: - Every suggestion differs from the current value

do {
    let profiles: [DeviceProfile] = [
        { var p = DeviceProfile(formFactor: .phone); p.network = .cellular; p.freeDiskBytes = 3 * gb; return p }(),
        { var p = DeviceProfile(formFactor: .tv); p.network = .wired; p.freeDiskBytes = 4 * gb; return p }(),
        { var p = DeviceProfile(formFactor: .pad); p.network = .wifi; p.networkIsConstrained = true; return p }(),
    ]
    for p in profiles {
        for r in R.recommendations(for: p, current: defaults) {
            check(r.currentLabel != r.recommendedLabel, "\(r.id) changes something")
            check(!r.reason.isEmpty && !r.title.isEmpty && !r.page.isEmpty, "\(r.id) is fully worded")
        }
        eq(Set(R.recommendations(for: p, current: defaults).map(\.id)).count,
           R.recommendations(for: p, current: defaults).count, "ids are unique")
    }
}

// MARK: - Apply writes the right keys

do {
    let ud = UserDefaults(suiteName: "settings-tests-\(UUID().uuidString)")!
    RecommendedChange.bufferSize("large").apply(to: ud)
    RecommendedChange.streamBufferSeconds(2).apply(to: ud)
    RecommendedChange.networkTimeout(30).apply(to: ud)
    RecommendedChange.maxRetries(3).apply(to: ud)
    RecommendedChange.bgRefreshIntervalMins(120).apply(to: ud)
    RecommendedChange.dvrStorageCapMB(5 * 1024).apply(to: ud)
    let s = DeviceLocalSettings.read(from: ud, dvrVisible: true)
    eq(s.bufferSize, "large", "streamBufferSize")
    eq(s.streamBufferSeconds, 2, "appBehaviorsStreamBufferSeconds")
    eq(s.networkTimeoutSeconds, 30, "networkTimeout")
    eq(s.maxRetries, 3, "maxRetries")
    eq(s.bgRefreshIntervalMins, 120, "bgRefreshIntervalMins")
    eq(s.dvrStorageCapMB, 5 * 1024, "dvrMaxLocalStorageMB")
    let empty = DeviceLocalSettings.read(from: UserDefaults(suiteName: "settings-tests-empty-\(UUID().uuidString)")!, dvrVisible: true)
    eq(empty, DeviceLocalSettings(), "unset keys read as the pages' defaults")
}

print("\(checks) checks, \(failures) failures")
if failures == 0 { print("ALL TESTS PASSED") } else { exit(1) }

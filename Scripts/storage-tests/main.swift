import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what)") }
}

// The same cases as the Android GuideStorageTest.
let mb: Int64 = 1024 * 1024
let sample = GuideStorageSample(programsPerDay: 40_000, cachedPrograms: 0, freeBytes: 600 * mb,
                                pastDaysLimit: 2, daysAheadSeen: 22, bytesPerProgram: 780, serverPastDays: 2)
@MainActor func with(_ change: (inout GuideStorageSample) -> Void) -> GuideStorageSample {
    var s = sample; change(&s); return s
}

check(GuideStorage.bytes(sample, days: 7) == 40_000 * 9 * 780, "days ahead plus kept past")
check(GuideStorage.bytes(sample, days: 1) == 40_000 * 2 * 780, "past never exceeds Guide Days")
check(GuideStorage.bytes(sample, days: 0) == 40_000 * 24 * 780, "All reaches the horizon")
check(GuideStorage.warning(sample, selected: 7) == nil, "a choice that fits has no warning")
check(GuideStorage.warning(sample, selected: 0)
      == "This needs about 710 MB and only 300 MB is available. 7 Days fits.", "warning names what fits")
check(GuideStorage.horizonDays(programsByDay: [0: 1_000, 1: 900, 13: 150, 60: 3]) == 14, "strays ignored")
check(GuideStorage.horizonDays(programsByDay: [:]) == 0, "no listings")
check(GuideStorage.availableLabel(sample) == "300 MB", "spare margin left out")
check(GuideStorage.warning(with { $0.cachedPrograms = 600_000 }, selected: 0) == nil, "cache counts as space")
check(GuideStorage.recommendedGuideDays(sample) == 7, "longest that fits")
check(GuideStorage.recommendedGuideDays(with { $0.freeBytes = 2_000 * mb }) == 0, "All when it fits")
check(GuideStorage.recommendedGuideDays(with { $0.freeBytes = 0 }) == nil, "nothing fits")
let long = with { $0.serverPastDays = 14; $0.freeBytes = 800 * mb }
@MainActor func longWith(_ free: Int64) -> GuideStorageSample { var s = long; s.freeBytes = free; return s }
check(GuideStorage.recommendedCatchupDays(long, guideDays: 7) == 0, "Guide Days already bounds the past")
check(GuideStorage.recommendedCatchupDays(longWith(900 * mb), guideDays: 14) == 3, "history shortened to fit")
check(GuideStorage.recommendedCatchupDays(longWith(0), guideDays: 7) == 1, "low space")
let gb = 1024 * mb
check(GuideStorage.rewindReserveBytes(enabled: false, depthMinutes: 30, availableBytes: 50 * gb) == 0, "rewind off")
check(GuideStorage.rewindReserveBytes(enabled: true, depthMinutes: 30, availableBytes: gb) == 0, "no room for rewind")
check(GuideStorage.rewindReserveBytes(enabled: true, depthMinutes: 30, availableBytes: 50 * gb) == 2_250_000_000,
      "one buffer reserved")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("all storage tests passed")

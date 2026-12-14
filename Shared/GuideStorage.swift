//
//  GuideStorage.swift
//  Aerio
//
//  What each Guide Days choice would take on this device, and which one to
//  recommend. Port of the Android GuideStorage. Foundation only, so
//  Scripts/storage-tests compiles it as is.
//

import Foundation

/// What this device holds now; the base for sizing the other choices.
struct GuideStorageSample: Equatable, Sendable {
    var programsPerDay: Int
    var cachedPrograms: Int
    var freeBytes: Int64
    /// Past days the app keeps at most (catch-up reach and history setting).
    var pastDaysLimit: Int
    /// Days ahead the cached guide reaches.
    var daysAheadSeen: Int
    var bytesPerProgram: Int64
    /// Past days the server offers, before the Catch-up History choice.
    var serverPastDays: Int
    /// Space Live Rewind needs, see `GuideStorage.rewindReserveBytes`.
    var rewindReserveBytes: Int64 = 0
}

enum GuideStorage {
    /// What "All" is estimated at when the cache does not yet show how far the
    /// server's guide goes.
    static let allMinDays = 14
    /// Free space never offered to the guide.
    static let spareBytes: Int64 = 300 * 1024 * 1024
    /// Buffer rate Live Rewind is sized at, as on Android.
    static let rewindBytesPerSecond: Int64 = 1_250_000

    /// What one program takes on disk, from the text its row repeats. The
    /// fixed part covers the numbers and record headers, the factor the space
    /// pages leave unused.
    static func programBytes(averageText: Double) -> Int64 {
        min(max(Int64((averageText + 100) * 1.15), 400), 1_500)
    }

    /// The last day still carrying a tenth of the next 24 hours' listings. A
    /// few stray programs months out must not size the whole guide.
    static func horizonDays(programsByDay: [Int: Int]) -> Int {
        let floor = (programsByDay[0] ?? 0) / 10
        return programsByDay.filter { $0.value > floor }.keys.max().map { $0 + 1 } ?? 0
    }

    /// Estimated cache size for `days` of Guide Days; 0 means All.
    static func bytes(_ sample: GuideStorageSample, days: Int) -> Int64 {
        let ahead = days == 0 ? max(sample.daysAheadSeen, allMinDays) : days
        let back = days == 0 ? sample.pastDaysLimit : min(days, sample.pastDaysLimit)
        return Int64(sample.programsPerDay) * Int64(ahead + back) * sample.bytesPerProgram
    }

    /// Free space plus the cache the guide replaces, less the margin kept spare.
    private static func budget(_ sample: GuideStorageSample) -> Int64 {
        max(sample.freeBytes + Int64(sample.cachedPrograms) * sample.bytesPerProgram
            - max(spareBytes, sample.rewindReserveBytes), 0)
    }

    static func fits(_ sample: GuideStorageSample, days: Int) -> Bool {
        bytes(sample, days: days) <= budget(sample)
    }

    static func sizeLabel(_ bytes: Int64) -> String {
        let mb = bytes / (1024 * 1024)
        if mb >= 1024 {
            return "about \(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), Double(mb) / 1024)) GB"
        }
        if mb >= 10 { return "about \((mb + 5) / 10 * 10) MB" }
        return "under 10 MB"
    }

    /// The room the estimates are compared against, for the section heading.
    static func availableLabel(_ sample: GuideStorageSample) -> String {
        let label = sizeLabel(budget(sample))
        return label.hasPrefix("about ") ? String(label.dropFirst(6)) : label
    }

    /// Nil when `selected` fits; otherwise what it needs and the largest
    /// choice that does fit.
    static func warning(_ sample: GuideStorageSample, selected: Int) -> String? {
        if fits(sample, days: selected) { return nil }
        let advice: String
        switch [14, 7, 3, 1].first(where: { fits(sample, days: $0) }) {
        case .none: advice = "This device is low on space."
        case .some(1): advice = "1 Day fits."
        case .some(let days): advice = "\(days) Days fits."
        }
        return "This needs \(sizeLabel(bytes(sample, days: selected))) and only \(availableLabel(sample)) is available. \(advice)"
    }

    /// Room to leave for one full Live Rewind buffer. Zero when it is off, or
    /// when the device could not hold one even with no guide at all, so it does
    /// not veto every choice on a small device.
    static func rewindReserveBytes(enabled: Bool, depthMinutes: Int, availableBytes: Int64) -> Int64 {
        let needed = Int64(depthMinutes) * 60 * rewindBytesPerSecond
        return enabled && availableBytes >= needed ? needed : 0
    }

    /// Longest first; 0 is All.
    private static let recommendationOrder = [0, 14, 7, 3, 1]

    /// The longest Guide Days that fits, nil when none does.
    static func recommendedGuideDays(_ sample: GuideStorageSample) -> Int? {
        recommendationOrder.first { fits(sample, days: $0) }
    }

    /// The longest Catch-up History that fits beside the chosen Guide Days.
    static func recommendedCatchupDays(_ sample: GuideStorageSample, guideDays: Int) -> Int {
        recommendationOrder.first { limit in
            var trial = sample
            trial.pastDaysLimit = limit == 0 ? sample.serverPastDays : min(sample.serverPastDays, limit)
            return fits(trial, days: guideDays)
        } ?? 1
    }
}

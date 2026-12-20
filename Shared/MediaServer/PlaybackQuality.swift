import Foundation

// Ported from the Android app (core/media/server/QualitySteps.kt).

/// A stream quality. A nil `maxKbps` is the original file.
struct Quality: Sendable, Equatable, Identifiable {
    let maxKbps: Int?
    let label: String
    var id: String { label }

    static let original = Quality(maxKbps: nil, label: "Original")
    static let all = [original, Quality(maxKbps: 8_000, label: "High (8 Mbps)"),
                      Quality(maxKbps: 4_000, label: "Medium (4 Mbps)"), Quality(maxKbps: 1_500, label: "Low (1.5 Mbps)")]

    /// One step down from `current`, or nil at the bottom.
    static func below(_ current: Quality) -> Quality? {
        guard let i = all.firstIndex(of: current), i + 1 < all.count else { return nil }
        return all[i + 1]
    }
}

/// Says when a connection is too slow for what is playing: repeated stalls, or one long one. One
/// hiccup is not enough, and neither is the wait after a seek.
struct StallWatch: Sendable {
    private var stalls: [Int64] = []
    private var since: Int64?
    private var played = false
    private var ignoreUntil: Int64 = 0

    /// A seek or a change of stream: forget what led up to it.
    mutating func reset(nowMs: Int64, started: Bool? = nil) {
        stalls = []
        since = nil
        played = started ?? played
        ignoreUntil = nowMs + 8_000
    }

    /// Call about once a second. True once when the quality should drop.
    mutating func tick(nowMs: Int64, buffering: Bool, wantsToPlay: Bool) -> Bool {
        if !buffering || !wantsToPlay {
            if !buffering && wantsToPlay { played = true }
            since = nil
            return false
        }
        let start: Int64
        if let since {
            start = since
        } else {
            start = nowMs
            since = nowMs
            if played && nowMs >= ignoreUntil { stalls.append(nowMs) }
        }
        stalls.removeAll { nowMs - $0 > 120_000 }
        let tooLong = nowMs - max(start, ignoreUntil) >= (played ? 12_000 : 25_000)
        if stalls.count < 3 && !tooLong { return false }
        reset(nowMs: nowMs)
        return true
    }
}

/// Where a title's intro is, from the server's own markers.
struct IntroMarker: Sendable, Equatable {
    let startMs: Int64
    let endMs: Int64

    func covers(_ positionMs: Int64) -> Bool { positionMs >= startMs && positionMs < endMs - 1_000 }
}

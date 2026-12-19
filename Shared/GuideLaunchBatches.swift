import Foundation

/// Which channels each early batch of the launch guide covers. Ported from
/// Android PlaylistViewModel.publishGuideBatches (9620c145): the stored guide
/// is published for the first 60 channels in guide order, then for the first
/// 300, then (by the full read) for the rest, so a large playlist's guide is
/// usable while it builds. Pure, so Scripts/guide-batch-tests compiles it.
enum GuideLaunchBatches {

    /// Channel count each early batch reaches, in guide order.
    static let ends = [60, 300]

    /// Guide order with `first` leading and duplicates dropped.
    static func ordered(order: [String], first: [String] = []) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(order.count)
        for id in first + order where seen.insert(id).inserted { out.append(id) }
        return out
    }

    /// The channel ids to READ for each early batch (each slice only adds the
    /// ids past the previous batch), or empty when the playlist fits in the
    /// first batch and the single full read is quicker. `first` (the rows on
    /// screen, if known) leads; duplicates are dropped.
    static func slices(order: [String], first: [String] = []) -> [[String]] {
        let ordered = Self.ordered(order: order, first: first)
        guard let firstEnd = ends.first, ordered.count > firstEnd else { return [] }
        var out: [[String]] = []
        var done = 0
        for end in ends {
            if done >= ordered.count { break }
            let upTo = min(end, ordered.count)
            out.append(Array(ordered[done..<upTo]))
            done = upTo
        }
        return out
    }
}

/// The order the rest of the launch guide is read in, after the early
/// batches: the rows on screen first, then everything else in guide order.
/// Each id is handed out once. Ported from Android core/guide/GuideLoadQueue.kt
/// (92d173f5).
struct GuideLoadQueue {
    private var pending: [String]
    private var pendingSet: Set<String>

    init(keys: [String], loaded: [String] = []) {
        let done = Set(loaded)
        var seen = Set<String>()
        pending = keys.filter { !done.contains($0) && seen.insert($0).inserted }
        pendingSet = Set(pending)
    }

    var isEmpty: Bool { pendingSet.isEmpty }

    /// The waiting rows in `visible`, else the next `chunk` in order.
    mutating func next(visible: [String], chunk: Int) -> [String] {
        var seen = Set<String>()
        var out = visible.filter { pendingSet.contains($0) && seen.insert($0).inserted }
        if out.isEmpty {
            for id in pending where pendingSet.contains(id) {
                out.append(id)
                if out.count >= chunk { break }
            }
        }
        pendingSet.subtract(out)
        // Drop handed-out ids from the front so the ordered walk stays cheap.
        while let first = pending.first, !pendingSet.contains(first) { pending.removeFirst() }
        return out
    }
}

/// Channel ids of the guide rows most recently laid out (on or near the
/// screen), so the launch guide reads them first. Written on the main actor
/// by the guide rows, read from the cache read off it.
final class GuideVisibleRows: @unchecked Sendable {
    static let shared = GuideVisibleRows()
    private let lock = NSLock()
    private var recent: [String] = []
    private let keep = 40

    func note(_ channelID: String) {
        lock.lock(); defer { lock.unlock() }
        recent.removeAll { $0 == channelID }
        recent.append(channelID)
        if recent.count > keep { recent.removeFirst(recent.count - keep) }
    }

    func snapshot() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return recent
    }
}

import Foundation

/// Which channels each early batch of the launch guide covers. Ported from
/// Android PlaylistViewModel.publishGuideBatches (9620c145): the stored guide
/// is published for the first 60 channels in guide order, then for the first
/// 300, then (by the full read) for the rest, so a large playlist's guide is
/// usable while it builds. Pure, so Scripts/guide-batch-tests compiles it.
enum GuideLaunchBatches {

    /// Channel count each early batch reaches, in guide order.
    static let ends = [60, 300]

    /// The channel ids to READ for each early batch (each slice only adds the
    /// ids past the previous batch), or empty when the playlist fits in the
    /// first batch and the single full read is quicker. `first` (the rows on
    /// screen, if known) leads; duplicates are dropped.
    static func slices(order: [String], first: [String] = []) -> [[String]] {
        var seen = Set<String>()
        var ordered: [String] = []
        ordered.reserveCapacity(order.count)
        for id in first + order where seen.insert(id).inserted { ordered.append(id) }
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

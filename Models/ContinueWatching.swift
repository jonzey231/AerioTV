import Foundation

/// The fields of a watch-progress row that decide whether it is listed.
/// A protocol so the logic tests can run without SwiftData.
protocol ContinueWatchingRow {
    var vodID: String { get }
    var vodType: String { get }
    var serverID: String? { get }
    var seriesID: String? { get }
    var positionMs: Int32 { get }
    var isFinished: Bool { get }
    var updatedAt: Date { get }
}

enum ContinueWatching {
    /// The rows Top Shelf lists, newest first: unfinished titles with a
    /// resume position, plus the queued next episode (position 0) of a series
    /// the viewer has finished an episode of. A position-0 row with no
    /// finished sibling (Play pressed, nothing watched) stays out. One row per
    /// series. Matches the Android TV Watch Next rule.
    static func rows<Row: ContinueWatchingRow>(_ all: [Row]) -> [Row] {
        func seriesKey(_ row: Row) -> String? {
            guard row.vodType == "episode", let seriesID = row.seriesID else { return nil }
            return "\(row.serverID ?? "")|\(seriesID)"
        }
        let watchedSeries = Set(all.filter(\.isFinished).compactMap(seriesKey))
        var listed = Set<String>()
        return all
            .filter { row in
                guard !row.isFinished else { return false }
                if row.positionMs > 0 { return true }
                return seriesKey(row).map(watchedSeries.contains) ?? false
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { listed.insert(seriesKey($0) ?? "\($0.serverID ?? "")|\($0.vodID)").inserted }
    }
}

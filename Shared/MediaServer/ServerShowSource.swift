import Foundation

/// A title only a media server has, opened on the same page as a playlist title (Android
/// core/media/ServerShowSource.kt). The page's item for it is a stand-in carrying
/// `ServerOnlyMarks.standInServerID` and an id "ms:<global key>" (or a library tile's
/// "plexlib:<global key>"), so no watchlist or hidden mark on it is ever synced. Its episodes are
/// the server's own, named by their global keys, and the server's position in each is the page's
/// progress: held on the page only, never written to this device's progress rows. Marking and
/// playing tell the server.
enum ServerShowSource {
    /// The id of a page item made here: "ms:" and the title's global key.
    static let idPrefix = "ms:"
    /// The stand-in ids a global key follows. A Continue Watching stand-in ("plex:") names an
    /// entry, not a title, so it is not one of them.
    private static let keyPrefixes = [idPrefix, "plexlib:"]

    static func pageID(_ key: String) -> String { idPrefix + key }

    /// The global key of the server title a page item stands for; nil for a playlist title.
    static func key(id: String, serverID: String) -> String? {
        guard serverID.uppercased() == ServerOnlyMarks.standInServerID else { return nil }
        for prefix in keyPrefixes where id.hasPrefix(prefix) {
            let key = String(id.dropFirst(prefix.count))
            return key.isEmpty ? nil : key
        }
        return nil
    }

    /// One season of a show, its episodes in order.
    struct Season: Sendable, Equatable {
        let number: Int
        let episodes: [ServerItem]
    }

    /// A show's episodes by season, seasons and episodes in order. One with no season number is in
    /// season 0, with the specials.
    static func seasons(_ episodes: [ServerItem]) -> [Season] {
        let bySeason = Dictionary(grouping: episodes) { $0.season ?? 0 }
        return bySeason.keys.sorted().map { number in
            Season(number: number, episodes: (bySeason[number] ?? []).sorted { ($0.episode ?? 0) < ($1.episode ?? 0) })
        }
    }

    /// The server's place in one episode as the page's mark; nil when it was never played. Part way
    /// through again after a full watch counts as part way through.
    static func mark(_ ep: ServerItem) -> WatchMark? {
        guard ep.viewOffsetMs > 0 || ep.viewCount > 0 else { return nil }
        let finished = ep.viewOffsetMs <= 0
        return WatchMark(positionMs: finished ? ep.durationMs : ep.viewOffsetMs, durationMs: ep.durationMs,
                         isFinished: finished,
                         // A watched episode the server gives no time for still counts, as the oldest.
                         updatedMs: max(ep.lastViewedAt * 1000, 1))
    }

    /// Every episode's mark, by its global key.
    static func marks(_ episodes: [ServerItem]) -> [String: WatchMark] {
        var out: [String: WatchMark] = [:]
        for ep in episodes { if let m = mark(ep) { out[ep.ratingKey] = m } }
        return out
    }

    /// An episode or movie as the server will have it once it takes a mark made here, shown at once.
    static func marked(_ item: ServerItem, watched: Bool, nowSec: Int64) -> ServerItem {
        var out = item
        out.viewOffsetMs = 0
        out.viewCount = watched ? max(item.viewCount, 1) : 0
        if watched { out.lastViewedAt = nowSec }
        return out
    }

    /// Where a movie resumes: part way and not watched through, as its server's own page had it.
    static func resumeMs(_ movie: ServerItem) -> Int64 {
        movie.viewOffsetMs > 0 && movie.viewCount == 0 ? movie.viewOffsetMs : 0
    }

    /// A movie's length for its meta line, "97 min"; empty when the server gives none.
    static func runtime(_ durationMs: Int64) -> String {
        durationMs > 0 ? "\((durationMs + 59_999) / 60_000) min" : ""
    }
}

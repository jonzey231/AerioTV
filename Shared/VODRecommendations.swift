import Foundation

/// "Recommended for You" on the Movies and TV Shows tabs (Android parity).
///
/// With a TMDB key: TMDB's recommendations for the titles the user has
/// WATCHED, matched to the library so every tile is playable. A title several
/// watched titles point at ranks higher, and more recent watches weigh more.
///
/// Without a key (or when TMDB leaves the row short): a rudimentary pass over
/// the WATCHLIST (the watch history stands in when the watchlist is empty).
/// It takes the provider groups those titles sit in, pulls the best-rated
/// titles from the same groups, and orders them with a per-day hash so the row
/// changes daily but not on every redraw.
///
/// Anything watched, in progress, on the watchlist or hidden is never
/// suggested. Ids are the catalog's `VODDisplayItem.id`.
enum VODRecommendations {
    static let seedLimit = 8
    static let rowLimit = 20
    /// Below this the rudimentary pass tops the row up.
    static let minimumFromTMDB = 8

    @MainActor
    static func recommended(store: VODStore, kind: VODItemType,
                            watchedIDs: [String], watchlistIDs: [String],
                            excludeIDs: Set<String>) async -> [VODDisplayItem] {
        let isMovie = kind == .movie
        let skip = excludeIDs.union(watchedIDs).union(watchlistIDs)
        var out: [VODDisplayItem] = []

        if TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey {
            let seeds = unique(watchedIDs, limit: seedLimit)
            let seedItems = await store.items(kind: kind, ids: seeds)
            var scores: [String: Int] = [:]
            var byID: [String: VODDisplayItem] = [:]
            for (index, id) in seeds.enumerated() {
                guard !Task.isCancelled, let seed = seedItems[id] else { continue }
                let stored = isMovie ? seed.movie?.tmdbID : seed.series?.tmdbID
                var tmdbID: String? = (stored?.isEmpty == false) ? stored : nil
                if tmdbID == nil {
                    tmdbID = await TMDBService.resolveID(forTitle: seed.tmdbSearchTitle, isMovie: isMovie, apiKey: apiKey)
                }
                guard let tmdbID else { continue }
                let recs = await TMDBService.recommendations(forTMDBID: tmdbID, isMovie: isMovie, apiKey: apiKey)
                guard !recs.isEmpty else { continue }
                let byTMDB = await store.itemsByTMDBID(kind: kind, tmdbIDs: recs.map(\.id))
                let byTitle = await store.itemsByNormalizedTitle(
                    kind: kind, titles: recs.map { VODCatalogStore.normalized($0.title) }, requireNoTMDBID: true)
                for rec in recs {
                    guard let hit = byTMDB[rec.id] ?? byTitle[VODCatalogStore.normalized(rec.title)],
                          !skip.contains(hit.id) else { continue }
                    scores[hit.id, default: 0] += seeds.count - index
                    byID[hit.id] = hit
                }
            }
            let ranked = scores.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            out = ranked.prefix(rowLimit).compactMap { byID[$0.key] }
        }

        if out.count < minimumFromTMDB, !Task.isCancelled {
            let seedIDs = unique(watchlistIDs.isEmpty ? watchedIDs : watchlistIDs, limit: seedLimit)
            let seedItems = await store.items(kind: kind, ids: seedIDs)
            var counts: [String: Int] = [:]
            for item in seedItems.values {
                if let category = item.categoryName, !category.isEmpty { counts[category, default: 0] += 1 }
            }
            let groups = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(4).map(\.key)
            if !groups.isEmpty {
                let have = Set(out.map(\.id))
                let pool = await store.topRated(kind: kind, categories: Array(groups), limit: 300)
                    .filter { !skip.contains($0.id) && !have.contains($0.id) }
                    .prefix(rowLimit * 3)
                let day = UInt64(Date().timeIntervalSince1970 / 86_400)
                let ordered = pool.sorted { dailyHash($0.id, day) < dailyHash($1.id, day) }
                for item in ordered {
                    if out.count >= rowLimit { break }
                    out.append(item)
                }
            }
        }
        return out
    }

    private static func unique(_ ids: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in ids where seen.insert(id).inserted {
            out.append(id)
            if out.count == limit { break }
        }
        return out
    }

    /// Stable across launches (Swift's own hashValue is seeded per process).
    private static func dailyHash(_ id: String, _ day: UInt64) -> UInt64 {
        let base = id.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) }
        return (base ^ day) &* 0x9E37_79B9_7F4A_7C15
    }
}

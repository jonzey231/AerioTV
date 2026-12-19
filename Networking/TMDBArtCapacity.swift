import Foundation

/// What the TMDB art pass does once the cache is full.
///
/// The cache keeps at most `TMDBArtCache.maxEntries` (60,000) titles, and a
/// playlist can carry far more: 133k movies and 34k series on the Android
/// twin's Chromecast HD (2026-12-19). The catalog walk never ran out of
/// titles, so every lookup evicted the oldest entry, about 100 every 30 s for
/// hours, and each launch looked the evicted ones up again. The oldest
/// entries are the first titles resolved, the rows on screen, so the art
/// people actually see was lost first.
///
/// Now the catalog walk stops when the next title would need a new slot in a
/// full cache. Priority titles (the rows on screen) still resolve and may
/// evict, and when one of them is shown again its entry is re-stamped, so
/// pruning drops titles nobody has looked at before titles on screen. Same
/// rules as Android's TmdbArtCapacity.
enum TMDBArtCapacity {
    /// Re-stamp a shown title at most this often, so a busy row writes nothing new.
    static let restampAfterSeconds: TimeInterval = 86_400

    /// True when the catalog walk must stop: the title has no entry yet and
    /// the cache already holds `max` titles. A cached title (an expired miss
    /// being retried) replaces its own entry and never grows the cache.
    static func walkMustStop(isCached: Bool, cachedCount: Int, max: Int) -> Bool {
        !isCached && cachedCount >= max
    }

    /// A shown title with real art whose stamp is older than `restampAfterSeconds`.
    /// A miss is never re-stamped: its stamp is the 30 day retry clock.
    static func needsRestamp(hasPoster: Bool, at: Date, now: Date) -> Bool {
        hasPoster && now.timeIntervalSince(at) > restampAfterSeconds
    }
}

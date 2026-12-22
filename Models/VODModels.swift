import Foundation
import SwiftUI
import SwiftData

// MARK: - Watch Progress (VOD resume tracking)

@Model
final class WatchProgress {
    /// VOD identifier (movie / episode ID). v1.6.8 (Codex A1):
    /// dropped the `@Attribute(.unique)` constraint so the same
    /// `vodID` can coexist for different `serverID`s, two
    /// Dispatcharr servers will routinely use overlapping numeric
    /// IDs for unrelated content, and the prior global-uniqueness
    /// constraint was silently overwriting one server's resume
    /// progress whenever the other server happened to use the
    /// same ID. Uniqueness is now enforced in code by
    /// `WatchProgressManager` via `(vodID, serverID)` lookups.
    /// Removing the constraint is a SwiftData lightweight migration
    /// existing data is preserved, the underlying SQLite index
    /// is just relaxed.
    var vodID: String
    var title: String
    var positionMs: Int32
    var durationMs: Int32
    var posterURL: String?
    var vodType: String          // "movie" or "episode"
    var updatedAt: Date
    var isFinished: Bool
    var streamURL: String?       // Resolved stream URL for resume playback
    var serverID: String?        // Server UUID for auth headers
    /// Parent series ID for episode-type progress entries. nil for movies.
    /// Used by the Top Shelf extension to build a `aerio://vod/series/<id>`
    /// deep link that navigates to the series detail (not the episode,
    /// which has no standalone detail view of its own).
    var seriesID: String?
    /// v1.7.3 (Issue #19): season + episode number for episode entries
    /// (0 for movies). Identifies the episode within its series.
    var seasonNumber: Int = 0
    var episodeNumber: Int = 0
    /// v1.7.3 (Issue #19): JSON `[UpNextEntry]` of the episodes that
    /// follow this one, captured from the loaded series at play time.
    /// When this episode finishes, the head is promoted into its own
    /// `WatchProgress` so Continue Watching advances to the next episode,
    /// and the remainder rides forward so a binge self-sustains without
    /// re-fetching the series. Local-only (deliberately not iCloud-synced).
    var upNextQueue: String?

    init(vodID: String, title: String, positionMs: Int32 = 0, durationMs: Int32 = 0,
         posterURL: String? = nil, vodType: String = "movie", updatedAt: Date = Date(),
         isFinished: Bool = false, streamURL: String? = nil, serverID: String? = nil,
         seriesID: String? = nil, seasonNumber: Int = 0, episodeNumber: Int = 0) {
        self.vodID = vodID
        self.title = title
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.posterURL = posterURL
        self.vodType = vodType
        self.updatedAt = updatedAt
        self.isFinished = isFinished
        self.streamURL = streamURL
        self.serverID = serverID
        self.seriesID = seriesID
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
    }
}

// MARK: - Up Next Queue Entry (Issue #19)

/// Lightweight Codable snapshot of an upcoming episode, stored as a
/// JSON array in `WatchProgress.upNextQueue`. Captured from the loaded
/// series when an episode starts playing so Continue Watching can
/// advance to the next episode on finish without a fresh series fetch.
struct UpNextEntry: Codable {
    let vodID: String
    let title: String
    let posterURL: String?
    let streamURL: String?
    let seasonNumber: Int
    let episodeNumber: Int
}

// MARK: - Watch Progress Manager

// MARK: - Watchlist

/// A title the user saved for later (Movies tab redesign, 2026-09-04).
/// One row per (vodID, serverID); uniqueness enforced in code by
/// `WatchlistManager`, same as WatchProgress.
@Model
final class WatchlistEntry {
    var vodID: String
    var title: String
    var posterURL: String?
    var vodType: String          // "movie" or "series"
    var serverID: String?
    var releaseYear: String
    var rating: String
    var addedAt: Date

    init(vodID: String, title: String, posterURL: String? = nil, vodType: String = "movie",
         serverID: String? = nil, releaseYear: String = "", rating: String = "", addedAt: Date = Date()) {
        self.vodID = vodID
        self.title = title
        self.posterURL = posterURL
        self.vodType = vodType
        self.serverID = serverID
        self.releaseYear = releaseYear
        self.rating = rating
        self.addedAt = addedAt
    }
}

@MainActor
enum WatchlistManager {
    /// Shared model context, set alongside WatchProgressManager's.
    static var modelContext: ModelContext?

    static func entry(vodID: String, serverID: String?) -> WatchlistEntry? {
        guard let context = modelContext else { return nil }
        let id = vodID
        let descriptor = FetchDescriptor<WatchlistEntry>(predicate: #Predicate { $0.vodID == id })
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.first { $0.serverID == serverID } ?? rows.first { $0.serverID == nil }
    }

    static func contains(_ item: VODDisplayItem) -> Bool {
        entry(vodID: item.id, serverID: item.serverID.uuidString) != nil
    }

    static func add(_ item: VODDisplayItem) {
        guard let context = modelContext,
              entry(vodID: item.id, serverID: item.serverID.uuidString) == nil else { return }
        context.insert(WatchlistEntry(
            vodID: item.id, title: item.name, posterURL: item.posterURL?.absoluteString,
            vodType: item.type == .series ? "series" : "movie",
            serverID: item.serverID.uuidString, releaseYear: item.releaseYear, rating: item.rating))
        try? context.save()
        clearTombstone(syncKey(item.id, item.serverID.uuidString))
        SyncManager.shared.pushPreferences()
        let isMovie = item.type != .series
        let year = Int(item.releaseYear.prefix(4))
        let name = item.name
        let tmdbId = isMovie ? item.movie?.tmdbID : item.series?.tmdbID
        Task { await MediaServerManager.shared.setWatchlisted(true, title: name, year: year, isMovie: isMovie, tmdbId: tmdbId) }
    }

    /// A title that came from the Plex watchlist: kept like any other, without telling Plex again.
    static func adopt(_ item: VODDisplayItem) {
        guard let context = modelContext,
              entry(vodID: item.id, serverID: item.serverID.uuidString) == nil else { return }
        context.insert(WatchlistEntry(
            vodID: item.id, title: item.name, posterURL: item.posterURL?.absoluteString,
            vodType: item.type == .series ? "series" : "movie",
            serverID: item.serverID.uuidString, releaseYear: item.releaseYear, rating: item.rating))
        try? context.save()
        clearTombstone(syncKey(item.id, item.serverID.uuidString))
        SyncManager.shared.pushPreferences()
    }

    /// Whether the person took this title off the list, so the Plex watchlist does not bring it back.
    static func isRemoved(_ item: VODDisplayItem) -> Bool {
        tombstones()[syncKey(item.id, item.serverID.uuidString)] != nil
    }

    static func remove(vodID: String, serverID: String?, alsoPlex: Bool = true) {
        guard let context = modelContext, let row = entry(vodID: vodID, serverID: serverID) else { return }
        let key = syncKey(row.vodID, row.serverID)
        if alsoPlex {
            let isMovie = row.vodType != "series"
            let year = Int(row.releaseYear.prefix(4))
            let name = row.title
            Task { await MediaServerManager.shared.setWatchlisted(false, title: name, year: year, isMovie: isMovie) }
        }
        context.delete(row)
        try? context.save()
        addTombstone(key)
        SyncManager.shared.pushPreferences()
    }

    // MARK: iCloud sync (2026-10-27)
    //
    // My List rides the preferences payload as one JSON blob of rows plus
    // removal tombstones, keyed by serverID + item id. A pull merges row
    // wise: a row is added unless a newer tombstone exists, and a tombstone
    // newer than the local row removes it, so a removal on one device is
    // not undone by another device's next push. Tombstones expire after
    // 90 days.

    private static let tombstonesKey = "watchlist.tombstones.v1"
    private static let tombstoneLifetime: TimeInterval = 90 * 24 * 60 * 60

    private struct SyncRow: Codable {
        var vodID: String
        var title: String
        var posterURL: String?
        var vodType: String
        var serverID: String?
        var releaseYear: String
        var rating: String
        var addedAt: Date
    }

    private struct SyncBlob: Codable {
        var rows: [SyncRow]
        var removed: [String: Date]
    }

    static func syncKey(_ vodID: String, _ serverID: String?) -> String { "\(serverID ?? "")|\(vodID)" }

    private static func tombstones() -> [String: Date] {
        guard let data = UserDefaults.standard.data(forKey: tombstonesKey),
              let map = try? JSONDecoder().decode([String: Date].self, from: data) else { return [:] }
        let cutoff = Date().addingTimeInterval(-tombstoneLifetime)
        return map.filter { $0.value > cutoff }
    }

    private static func saveTombstones(_ map: [String: Date]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: tombstonesKey)
        }
    }

    private static func addTombstone(_ key: String) {
        var map = tombstones(); map[key] = Date(); saveTombstones(map)
    }

    private static func clearTombstone(_ key: String) {
        var map = tombstones()
        guard map.removeValue(forKey: key) != nil else { return }
        saveTombstones(map)
    }

    static func syncBlob() -> Data? {
        guard let context = modelContext,
              let all = try? context.fetch(FetchDescriptor<WatchlistEntry>()) else { return nil }
        // Titles only the media server has stay on this device (ServerOnlyMarks).
        let rows = ServerOnlyMarks.shareable(all, vodID: { $0.vodID }, serverID: { $0.serverID })
        let blob = SyncBlob(
            rows: rows.map { SyncRow(vodID: $0.vodID, title: $0.title, posterURL: $0.posterURL,
                                     vodType: $0.vodType, serverID: $0.serverID,
                                     releaseYear: $0.releaseYear, rating: $0.rating, addedAt: $0.addedAt) }
                .sorted { syncKey($0.vodID, $0.serverID) < syncKey($1.vodID, $1.serverID) },
            removed: tombstones().filter { !ServerOnlyMarks.isServerWatchKey($0.key) })
        if blob.rows.isEmpty && blob.removed.isEmpty { return nil }
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        return try? enc.encode(blob)
    }

    static func mergeSyncBlob(_ data: Data, replace: Bool) {
        guard let context = modelContext,
              let blob = try? JSONDecoder().decode(SyncBlob.self, from: data),
              let locals = try? context.fetch(FetchDescriptor<WatchlistEntry>()) else { return }
        var localTomb = tombstones()
        // A remote list never adds, tombstones or removes a server-only title (ServerOnlyMarks).
        for (k, t) in blob.removed where !ServerOnlyMarks.isServerWatchKey(k) && (localTomb[k] ?? .distantPast) < t { localTomb[k] = t }
        let localByKey = Dictionary(locals.map { (syncKey($0.vodID, $0.serverID), $0) },
                                    uniquingKeysWith: { a, _ in a })
        let remoteKeys = Set(blob.rows.map { syncKey($0.vodID, $0.serverID) })
        var changed = false
        for row in blob.rows where !ServerOnlyMarks.isServerMark(vodID: row.vodID, serverID: row.serverID) {
            let k = syncKey(row.vodID, row.serverID)
            if localByKey[k] != nil { continue }
            if !replace, let t = localTomb[k], t >= row.addedAt { continue }
            context.insert(WatchlistEntry(vodID: row.vodID, title: row.title, posterURL: row.posterURL,
                                          vodType: row.vodType, serverID: row.serverID,
                                          releaseYear: row.releaseYear, rating: row.rating,
                                          addedAt: row.addedAt))
            localTomb.removeValue(forKey: k)
            changed = true
        }
        for (k, local) in localByKey where !ServerOnlyMarks.isServerMark(vodID: local.vodID, serverID: local.serverID) {
            let tombstoned = (localTomb[k].map { $0 > local.addedAt } ?? false) && !remoteKeys.contains(k)
            if tombstoned || (replace && !remoteKeys.contains(k)) {
                context.delete(local)
                changed = true
            }
        }
        saveTombstones(localTomb)
        if changed { try? context.save() }
    }

    static func toggle(_ item: VODDisplayItem) {
        if contains(item) {
            remove(vodID: item.id, serverID: item.serverID.uuidString)
        } else {
            add(item)
        }
    }
}

@MainActor
enum WatchProgressManager {
    /// Shared model context, set by the app on launch from the SwiftUI model container.
    static var modelContext: ModelContext?

    /// Save or update watch progress. Call from main thread.
    ///
    /// Merge semantics: optional fields (posterURL, streamURL, serverID,
    /// seriesID) only overwrite existing values when they are non-nil, so
    /// periodic save calls from the player don't stomp on the seriesID
    /// that was set once from the detail view when playback started.
    ///
    /// v1.6.8 (Codex A1): uniqueness is now enforced in code by the
    /// `(vodID, serverID)` lookup below rather than the SwiftData
    /// `@Attribute(.unique)` constraint. Two servers can have
    /// independent resume positions for the same `vodID`. Legacy
    /// rows from before A1 (no `serverID` populated) are adopted by
    /// the first save that supplies a `serverID`, the same row gets
    /// its `serverID` field set rather than a duplicate being
    /// inserted.
    static func save(vodID: String, title: String, positionMs: Int32, durationMs: Int32,
                     posterURL: String? = nil, vodType: String = "movie", isFinished: Bool = false,
                     streamURL: String? = nil, serverID: String? = nil,
                     seriesID: String? = nil,
                     seasonNumber: Int? = nil, episodeNumber: Int? = nil,
                     upNextQueue: String? = nil) {
        guard let context = modelContext else { return }
        let row = write(in: context, vodID: vodID, title: title, positionMs: positionMs, durationMs: durationMs,
                        posterURL: posterURL, vodType: vodType, isFinished: isFinished, streamURL: streamURL,
                        serverID: serverID, seriesID: seriesID, seasonNumber: seasonNumber, episodeNumber: episodeNumber,
                        upNextQueue: upNextQueue)
        try? context.save()
        NotificationCenter.default.post(name: .watchProgressDidChange, object: nil)
        // A playlist title the Plex server also has is reported there as well. The row names an
        // episode's show and number, which the player does not know from Continue Watching.
        MediaPlaylistWatch.shared.saved(MediaPlaylistWatch.Played(
            vodID: vodID, title: title, vodType: vodType,
            positionMs: Int64(positionMs), durationMs: Int64(durationMs), isFinished: isFinished,
            serverID: row.serverID, seriesID: row.seriesID, season: row.seasonNumber, episode: row.episodeNumber))
    }

    // MARK: The playlist's copy of a media server title

    /// Where the playlist's copy of a server title was left, and when.
    static func place(of copy: MediaPlaylistWatch.PlaylistCopy) -> (place: PlaylistCopyRules.Place, updatedMs: Int64)? {
        guard let context = modelContext,
              let row = pickMatch(matchingProgress(context: context, vodID: copy.title.id), serverID: copy.serverID, claimLegacy: true)
        else { return nil }
        return (PlaylistCopyRules.Place(positionMs: Int64(row.positionMs), durationMs: Int64(row.durationMs), isFinished: row.isFinished),
                Int64(row.updatedAt.timeIntervalSince1970 * 1000))
    }

    /// The server's copy is at `positionMs` of `durationMs`: the playlist copy's row moves along.
    /// The servers are told by the player itself, so nothing is reported from here.
    static func moveAlong(_ copy: MediaPlaylistWatch.PlaylistCopy, positionMs: Int64, durationMs: Int64) {
        guard let context = modelContext, positionMs > 0, durationMs > 0 else { return }
        let finished = WatchRules.isWatched(positionMs: positionMs, durationMs: durationMs)
        let place = PlaylistCopyRules.moved(self.place(of: copy)?.place, positionMs: positionMs, durationMs: durationMs, finished: finished)
        let title = copy.title
        let existing = pickMatch(matchingProgress(context: context, vodID: title.id), serverID: copy.serverID, claimLegacy: true)
        let wasFinished = existing?.isFinished ?? false
        let row = existing ?? WatchProgress(
            vodID: title.id, title: title.title, posterURL: title.posterURL,
            vodType: copy.seriesID == nil ? "movie" : "episode", streamURL: title.streamURL)
        if existing == nil { context.insert(row) }
        row.positionMs = Int32(clamping: place.positionMs)
        row.durationMs = Int32(clamping: place.durationMs)
        row.isFinished = place.isFinished
        row.updatedAt = Date()
        row.serverID = copy.serverID
        if row.streamURL == nil { row.streamURL = title.streamURL }
        if let seriesID = copy.seriesID {
            row.seriesID = seriesID
            row.seasonNumber = title.season
            row.episodeNumber = title.episode
            let later = (copy.later ?? []).prefix(50).map {
                UpNextEntry(vodID: $0.id, title: $0.title, posterURL: $0.posterURL, streamURL: $0.streamURL,
                            seasonNumber: $0.season, episodeNumber: $0.episode)
            }
            if let queue = encodeQueue(later) { row.upNextQueue = queue }
            if finished, !wasFinished { advanceUpNext(from: row, context: context) }
        }
        try? context.save()
        NotificationCenter.default.post(name: .watchProgressDidChange, object: nil)
    }

    /// The episodes of a playlist show this device has saved, newest first, with what is queued after each.
    static func savedEpisodes(seriesID: String, serverID: String) -> [PlaylistCopyRules.Listed] {
        guard let context = modelContext else { return [] }
        let wanted: String? = seriesID
        let descriptor = FetchDescriptor<WatchProgress>(predicate: #Predicate { $0.seriesID == wanted },
                                                        sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.filter { $0.serverID == serverID || $0.serverID == nil }.map { row in
            let queue = row.upNextQueue?.data(using: .utf8).flatMap { try? JSONDecoder().decode([UpNextEntry].self, from: $0) }
            return PlaylistCopyRules.Listed(
                episode: PlaylistEpisode(id: row.vodID, title: row.title, posterURL: row.posterURL, streamURL: row.streamURL,
                                         season: row.seasonNumber, episode: row.episodeNumber),
                later: queue?.map {
                    PlaylistEpisode(id: $0.vodID, title: $0.title, posterURL: $0.posterURL, streamURL: $0.streamURL,
                                    season: $0.seasonNumber, episode: $0.episodeNumber)
                })
        }
    }

    /// One episode of a season marked as a whole.
    struct SeasonEpisode {
        let vodID: String
        let title: String
        let posterURL: String?
        let streamURL: String?
        let serverID: String
        let seriesID: String
        let seasonNumber: Int
        let episodeNumber: Int
    }

    /// A whole season watched or unwatched: the same rows as marking each episode, in order, but
    /// saved, synced and sent to the media servers once.
    static func markSeason(_ episodes: [SeasonEpisode], watched: Bool) {
        guard let context = modelContext, !episodes.isEmpty else { return }
        for ep in episodes {
            let matches = matchingProgress(context: context, vodID: ep.vodID)
            guard watched else {
                for row in matches where row.serverID == ep.serverID || row.serverID == nil { context.delete(row) }
                continue
            }
            // Already watched: it keeps the day it was.
            if pickMatch(matches, serverID: ep.serverID, claimLegacy: true)?.isFinished == true { continue }
            write(in: context, vodID: ep.vodID, title: ep.title, positionMs: 0, durationMs: 0,
                  posterURL: ep.posterURL, vodType: "episode", isFinished: true, streamURL: ep.streamURL,
                  serverID: ep.serverID, seriesID: ep.seriesID, seasonNumber: ep.seasonNumber,
                  episodeNumber: ep.episodeNumber, upNextQueue: nil)
        }
        try? context.save()
        NotificationCenter.default.post(name: .watchProgressDidChange, object: nil)
        MediaPlaylistWatch.shared.seasonMarked(vodIDs: episodes.map(\.vodID), watched: watched)
    }

    /// `save` without saving the context or telling anyone. Returns the row.
    @discardableResult
    private static func write(in context: ModelContext, vodID: String, title: String, positionMs: Int32, durationMs: Int32,
                              posterURL: String?, vodType: String, isFinished: Bool, streamURL: String?, serverID: String?,
                              seriesID: String?, seasonNumber: Int?, episodeNumber: Int?, upNextQueue: String?) -> WatchProgress {
        // The title is playing: a launch annotation held for it is written
        // first, in the order an ordinary launch writes them.
        if let held = deferredAnnotation, held.key == "\(serverID ?? "")|\(vodID)" {
            deferredAnnotation = nil
            held.apply()
        }
        let matches = matchingProgress(context: context, vodID: vodID)
        let existing = pickMatch(matches, serverID: serverID, claimLegacy: true)

        if let existing {
            let wasFinished = existing.isFinished
            // 2026-09-11: never regress a saved position back to zero. A
            // zero here means "the caller had nothing to report", not
            // "start this title over": the detail sheet used to stamp
            // metadata through this call and wiped the resume point plus
            // the duration the Continue Watching progress bar needs. An
            // explicit reset goes through `delete` instead.
            if positionMs > 0 { existing.positionMs = positionMs }
            if durationMs > 0 { existing.durationMs = durationMs }
            existing.updatedAt = Date()
            existing.isFinished = isFinished
            if let poster = posterURL { existing.posterURL = poster }
            if let url = streamURL { existing.streamURL = url }
            if let sid = serverID { existing.serverID = sid }
            if let ser = seriesID { existing.seriesID = ser }
            if let s = seasonNumber { existing.seasonNumber = s }
            if let e = episodeNumber { existing.episodeNumber = e }
            if let q = upNextQueue { existing.upNextQueue = q }
            // v1.7.3 (Issue #19): when an episode first crosses into
            // "finished", promote the next item in its up-next queue so
            // the series stays in Continue Watching pointing at the next
            // episode instead of disappearing.
            if !wasFinished, isFinished, existing.vodType == "episode" {
                advanceUpNext(from: existing, context: context)
            }
            return existing
        } else {
            let progress = WatchProgress(vodID: vodID, title: title, positionMs: positionMs,
                                         durationMs: durationMs, posterURL: posterURL,
                                         vodType: vodType, isFinished: isFinished,
                                         streamURL: streamURL, serverID: serverID,
                                         seriesID: seriesID,
                                         seasonNumber: seasonNumber ?? 0,
                                         episodeNumber: episodeNumber ?? 0)
            progress.upNextQueue = upNextQueue
            context.insert(progress)
            if isFinished, vodType == "episode" {
                advanceUpNext(from: progress, context: context)
            }
            return progress
        }
    }

    /// Metadata-only upsert. Use this when playback has NOT produced a
    /// position yet and the caller only wants to stamp context
    /// (`seriesID`, season/episode numbers, poster, up-next queue) before
    /// the player launches.
    ///
    /// When a row already exists, position, duration and the finished
    /// flag are left untouched; only the optional metadata and
    /// `upNextQueue` are merged in. When no row exists, one is created
    /// with a zero position so the metadata has somewhere to live.
    static func annotate(vodID: String, title: String,
                         posterURL: String? = nil, vodType: String = "movie",
                         streamURL: String? = nil, serverID: String? = nil,
                         seriesID: String? = nil,
                         seasonNumber: Int? = nil, episodeNumber: Int? = nil,
                         upNextQueue: String? = nil) {
        guard let context = modelContext else { return }
        let matches = matchingProgress(context: context, vodID: vodID)
        let existing = pickMatch(matches, serverID: serverID, claimLegacy: true)

        if let existing {
            existing.updatedAt = Date()
            if let poster = posterURL { existing.posterURL = poster }
            if let url = streamURL { existing.streamURL = url }
            if let sid = serverID { existing.serverID = sid }
            if let ser = seriesID { existing.seriesID = ser }
            if let s = seasonNumber { existing.seasonNumber = s }
            if let e = episodeNumber { existing.episodeNumber = e }
            if let q = upNextQueue { existing.upNextQueue = q }
        } else {
            let progress = WatchProgress(vodID: vodID, title: title, positionMs: 0,
                                         durationMs: 0, posterURL: posterURL,
                                         vodType: vodType, isFinished: false,
                                         streamURL: streamURL, serverID: serverID,
                                         seriesID: seriesID,
                                         seasonNumber: seasonNumber ?? 0,
                                         episodeNumber: episodeNumber ?? 0)
            progress.upNextQueue = upNextQueue
            context.insert(progress)
        }
        try? context.save()
        NotificationCenter.default.post(name: .watchProgressDidChange, object: nil)
    }

    /// A launch annotation held until the title plays (owner 2026-11-17):
    /// a title started for an AirPlay receiver that cannot play leaves no
    /// trace, so no row is created or touched (and nothing is pushed to
    /// sync) until the first position save for it. Only the latest start
    /// is held.
    private static var deferredAnnotation: (key: String, apply: @MainActor () -> Void)?

    static func annotateWhenPlayed(vodID: String, serverID: String?,
                                   _ annotation: @escaping @MainActor () -> Void) {
        deferredAnnotation = ("\(serverID ?? "")|\(vodID)", annotation)
    }

    static func discardDeferredAnnotation() {
        deferredAnnotation = nil
    }

    /// The parent series id stamped on an episode's row (nil when the
    /// episode was never annotated, or for a movie).
    static func seriesID(vodID: String, serverID: String? = nil) -> String? {
        guard let context = modelContext else { return nil }
        let matches = matchingProgress(context: context, vodID: vodID)
        return pickMatch(matches, serverID: serverID, claimLegacy: false)?.seriesID
    }

    /// Get saved position for a VOD item. Returns nil if no progress or already finished.
    ///
    /// v1.6.8 (Codex A1): pass `serverID` so cross-server collisions
    /// resolve to the right progress entry. Calls without a
    /// `serverID` fall back to the first matching `vodID` row, which
    /// covers legacy code paths and pre-A1 rows where `serverID` was
    /// never populated.
    static func getResumePosition(vodID: String, serverID: String? = nil) -> Int32? {
        guard let context = modelContext else { return nil }
        let matches = matchingProgress(context: context, vodID: vodID)
        let progress = pickMatch(matches, serverID: serverID, claimLegacy: false)
        let local: Int32? = {
            guard let progress, !progress.isFinished, progress.positionMs > 0 else { return nil }
            return progress.positionMs
        }()
        // The Plex server's position wins when it is newer and the title is the same length.
        let updatedMs = Int64((progress?.updatedAt.timeIntervalSince1970 ?? 0) * 1000)
        let merged = MediaPlaylistWatch.shared.resume(vodID: vodID, localMs: local.map(Int64.init), localUpdatedMs: updatedMs,
                                                      localDurationMs: Int64(progress?.durationMs ?? 0))
        return merged.flatMap { Int32(exactly: $0) } ?? local
    }

    /// GH #75: saved position + duration + finished flag for a row, or
    /// nil when nothing was ever saved. Unlike `getResumePosition` this
    /// also reports finished rows so a list can render "Watched".
    struct Snapshot {
        let positionMs: Int32
        let durationMs: Int32
        let isFinished: Bool
        /// 0...1 fraction watched; nil when the duration is unknown.
        var fraction: Double? {
            guard durationMs > 0 else { return nil }
            return min(1, max(0, Double(positionMs) / Double(durationMs)))
        }
    }

    static func snapshot(vodID: String, serverID: String? = nil) -> Snapshot? {
        guard let context = modelContext else { return nil }
        let matches = matchingProgress(context: context, vodID: vodID)
        guard let progress = pickMatch(matches, serverID: serverID, claimLegacy: false) else { return nil }
        return Snapshot(positionMs: progress.positionMs, durationMs: progress.durationMs,
                        isFinished: progress.isFinished)
    }

    /// Delete a specific watch progress entry.
    ///
    /// v1.6.8 (Codex A1): pass `serverID` to delete only that
    /// server's row. Without `serverID`, every `vodID`-matching row
    /// is removed (legacy behaviour preserved for callers that
    /// haven't been updated). When `serverID` is supplied the
    /// matching row plus any pre-A1 legacy nil-`serverID` row are
    /// removed together so old rows don't linger after the user
    /// clears progress on the same item.
    static func delete(vodID: String, serverID: String? = nil) {
        guard let context = modelContext else { return }
        let matches = matchingProgress(context: context, vodID: vodID)
        let toDelete: [WatchProgress] = {
            if let serverID {
                return matches.filter { $0.serverID == serverID || $0.serverID == nil }
            }
            return matches
        }()
        guard !toDelete.isEmpty else { return }
        for row in toDelete { context.delete(row) }
        try? context.save()
        NotificationCenter.default.post(name: .watchProgressDidChange, object: nil)
    }

    // MARK: - Up Next (Issue #19)

    /// Promote the next unwatched episode from a just-finished episode's
    /// `upNextQueue` into its own `WatchProgress`, carrying the remaining
    /// queue forward so a binge keeps surfacing the next episode in
    /// Continue Watching without re-opening the series. Skips entries
    /// already finished (out-of-order viewing). No-op at the end of the
    /// queue, so the series then drops off Continue Watching as before.
    /// The caller saves the context.
    private static func advanceUpNext(from finished: WatchProgress, context: ModelContext) {
        guard let json = finished.upNextQueue,
              let data = json.data(using: .utf8),
              var queue = try? JSONDecoder().decode([UpNextEntry].self, from: data),
              !queue.isEmpty else { return }
        let serverID = finished.serverID
        let seriesID = finished.seriesID
        while !queue.isEmpty {
            let head = queue.removeFirst()
            let rows = matchingProgress(context: context, vodID: head.vodID)
                .filter { serverID == nil || $0.serverID == serverID || $0.serverID == nil }
            if let row = rows.first {
                // Already watched out of order: skip to the next entry.
                if row.isFinished { continue }
                // Already started or seeded: just refresh its forward queue.
                row.upNextQueue = encodeQueue(queue)
                return
            }
            let seeded = WatchProgress(
                vodID: head.vodID, title: head.title, positionMs: 0, durationMs: 0,
                posterURL: head.posterURL, vodType: "episode", isFinished: false,
                streamURL: head.streamURL, serverID: serverID, seriesID: seriesID,
                seasonNumber: head.seasonNumber, episodeNumber: head.episodeNumber)
            seeded.upNextQueue = encodeQueue(queue)
            context.insert(seeded)
            return
        }
    }

    private static func encodeQueue(_ queue: [UpNextEntry]) -> String? {
        guard !queue.isEmpty,
              let data = try? JSONEncoder().encode(queue) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Private helpers

    /// Fetch every `WatchProgress` row matching `vodID`. With the
    /// post-A1 schema this can return more than one row (one per
    /// server). `pickMatch` narrows to the right one.
    private static func matchingProgress(context: ModelContext, vodID: String) -> [WatchProgress] {
        let descriptor = FetchDescriptor<WatchProgress>(predicate: #Predicate { $0.vodID == vodID })
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Resolve the right row out of a `vodID`-matching set using
    /// `serverID`. Preference order:
    ///   1. Exact `serverID` match.
    ///   2. Legacy nil-`serverID` row (pre-A1 data), when
    ///      `claimLegacy` is true the caller is responsible for
    ///      setting the row's `serverID` so it stops being legacy
    ///      on subsequent reads.
    ///   3. When the caller passed no `serverID`, fall back to the
    ///      first row regardless of its `serverID` (legacy callers).
    private static func pickMatch(_ rows: [WatchProgress],
                                  serverID: String?,
                                  claimLegacy: Bool) -> WatchProgress? {
        guard let serverID else { return rows.first }
        if let exact = rows.first(where: { $0.serverID == serverID }) { return exact }
        if claimLegacy, let legacy = rows.first(where: { $0.serverID == nil }) {
            return legacy
        }
        return nil
    }
}

// MARK: - Continue Watching Section (SwiftUI)

struct ContinueWatchingSection: View {
    let vodType: String   // "movie" or "episode"
    /// Active playlist scope (Logan 2026-08-12: everything media related is
    /// per playlist). Without it the row surfaced watch progress from EVERY
    /// playlist, and resuming an inactive playlist's item played THAT
    /// server's stream URL from under the active one. Rows with a nil
    /// serverID predate per-server progress and stay visible everywhere
    /// rather than vanishing after an update.
    var activeServerID: String? = nil
    var headers: [String: String] = [:]
    var onPlay: ((WatchProgress) -> Void)?
    /// Loaded series for the active server, used to resolve an episode's
    /// parent show artwork + title for the card. The stored progress row
    /// only carries the episode's own still + title, so the show poster
    /// and name come from here (looked up by `seriesID`).
    var series: [VODDisplayItem] = []
    /// Optional "View Series" action for episode cards. When provided,
    /// long-pressing an episode card offers View Series, which navigates
    /// to that show's detail page (all seasons and episodes), the same
    /// destination as selecting the series from the main grid. Movies and
    /// not-yet-loaded series do not surface the option.
    var onOpenSeries: ((VODDisplayItem) -> Void)?
    /// Loaded movies for the active server; drives the movie cards'
    /// long-press "View Movie" action (Logan 2026-08-26: jumping to the
    /// full detail page used to require finding the grid listing by
    /// search/scroll). Same lookup-by-id pattern as `series`.
    var movies: [VODDisplayItem] = []
    var onOpenMovie: ((VODDisplayItem) -> Void)?

    @Query(
        filter: #Predicate<WatchProgress> { !$0.isFinished },
        sort: \WatchProgress.updatedAt, order: .reverse
    ) private var allProgress: [WatchProgress]

    /// Observed so hiding a title from this rail removes the card at once.
    @ObservedObject private var hiddenTitles = HiddenVODStore.shared

    /// Titles behind the visible progress rows, resolved from the paged VOD
    /// catalog by id. The rail used to be handed the WHOLE movie and series
    /// libraries just to look a dozen ids up, which a 350,000 title catalog
    /// cannot do. `series` / `movies` remain as an override for callers that
    /// already hold the rows.
    @State private var resolvedSeries: [String: VODDisplayItem] = [:]
    @State private var resolvedMovies: [String: VODDisplayItem] = [:]

    private var resolveKey: String {
        items.map { "\($0.vodType):\($0.vodID):\($0.seriesID ?? "")" }.joined(separator: ",")
    }

    private func parentSeries(_ progress: WatchProgress) -> VODDisplayItem? {
        guard let id = progress.seriesID else { return nil }
        return resolvedSeries[id] ?? series.first(where: { $0.id == id })
    }

    private func movieItem(_ progress: WatchProgress) -> VODDisplayItem? {
        resolvedMovies[progress.vodID] ?? movies.first(where: { $0.id == progress.vodID })
    }

    private func resolveCatalogRows() async {
        let seriesIDs = Array(Set(items.compactMap(\.seriesID)))
        let movieIDs = Array(Set(items.filter { $0.vodType == "movie" }.map(\.vodID)))
        if !seriesIDs.isEmpty {
            resolvedSeries = await VODStore.shared.items(kind: .series, ids: seriesIDs)
        }
        if !movieIDs.isEmpty {
            resolvedMovies = await VODStore.shared.items(kind: .movie, ids: movieIDs)
        }
    }

    private var items: [WatchProgress] {
        allProgress.filter { progress in
            guard progress.vodType == vodType else { return false }
            // A title the user hid drops out of Continue Watching as well;
            // an episode row follows its parent show's hidden state.
            if isHidden(progress) { return false }
            guard let activeServerID else { return true }
            return progress.serverID == nil || progress.serverID == activeServerID
        }
    }

    private func isHidden(_ progress: WatchProgress) -> Bool {
        let store = HiddenVODStore.shared
        if progress.vodType == "episode" {
            guard let seriesID = progress.seriesID else { return false }
            return store.isHidden(type: "series", id: seriesID, serverID: progress.serverID ?? activeServerID)
        }
        return store.isHidden(type: "movie", id: progress.vodID,
                              serverID: progress.serverID ?? activeServerID)
    }

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: {
                #if os(tvOS)
                return CGFloat(20)
                #else
                return CGFloat(8)
                #endif
            }()) {
                Text("Continue Watching")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, 16)
                    .zIndex(0)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: {
                        #if os(tvOS)
                        return CGFloat(24)
                        #else
                        return CGFloat(12)
                        #endif
                    }()) {
                        ForEach(items) { progress in
                            let display = resolveDisplay(progress)
                            let fraction = progress.durationMs > 0
                                ? Double(progress.positionMs) / Double(progress.durationMs)
                                : 0
                            // Parent show for an episode card (nil for a
                            // movie, or until the series list has loaded).
                            // Drives the long-press "Open Series" action.
                            let parentSeries: VODDisplayItem? = progress.vodType == "episode"
                                ? parentSeries(progress)
                                : nil
                            Button {
                                onPlay?(progress)
                            } label: {
                                ContinueWatchingCard(
                                    posterURLString: display.poster,
                                    title: display.title,
                                    subtitle: display.subtitle,
                                    fraction: fraction,
                                    headers: headers
                                )
                            }
                            #if os(tvOS)
                            .buttonStyle(TVCardButtonStyle())
                            #else
                            .buttonStyle(.plain)
                            #endif
                            .contextMenu {
                                // Episodes with a loaded parent series get a
                                // View Series action that jumps to the full
                                // show page, same as picking it from the grid.
                                if let parentSeries, let onOpenSeries {
                                    Button {
                                        onOpenSeries(parentSeries)
                                    } label: {
                                        Label("View Series", systemImage: "rectangle.stack")
                                    }
                                }
                                // Movies get the mirror: View Movie jumps to
                                // the detail page without hunting the grid.
                                // Catalog row preferred (full metadata);
                                // otherwise a minimal item synthesized from
                                // the progress row - the detail page loads
                                // providers/versions by numeric id anyway,
                                // so the option never depends on catalog
                                // load timing.
                                if progress.vodType == "movie", let onOpenMovie {
                                    let target = movieItem(progress)
                                        ?? Self.syntheticMovieItem(from: progress)
                                    let _ = debugLog("[CW-MENU] vodID=\(progress.vodID) catalogMatch=\(movieItem(progress) != nil)")
                                    if let target {
                                        Button {
                                            onOpenMovie(target)
                                        } label: {
                                            Label("View Movie", systemImage: "info.circle")
                                        }
                                    }
                                }
                                // Hide the title outright (it leaves every
                                // on-demand list, shelf and search result
                                // until unhidden from the Hidden category).
                                if let target = (progress.vodType == "episode"
                                                 ? parentSeries
                                                 : (movieItem(progress)
                                                    ?? Self.syntheticMovieItem(from: progress))) {
                                    HiddenVODStore.menuButton(target)
                                }
                                Button(role: .destructive) {
                                    // v1.6.8 (Codex A1): pass serverID so we
                                    // delete only this server's row when the
                                    // user has progress on the same vodID
                                    // from another playlist.
                                    WatchProgressManager.delete(
                                        vodID: progress.vodID,
                                        serverID: progress.serverID
                                    )
                                } label: {
                                    Label("Remove from Continue Watching", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    #if os(tvOS)
                    .padding(.vertical, 20)
                    #endif
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 8)
            #if os(tvOS)
            // Make the whole rail one focus section so D-pad Down from
            // the pills/header above lands on the first card here, rather
            // than skipping to a grid poster sitting directly below it.
            // tvOS focus weighs horizontal alignment heavily, so the
            // leftmost card would otherwise be passed over.
            .focusSection()
            #endif
            .task(id: resolveKey) { await resolveCatalogRows() }
        }
    }

    /// Minimal display item for a movie whose catalog row hasn't loaded
    /// (or whose id space drifted): enough for VODDetailView to render
    /// and to fetch providers/versions by the numeric id. Requires a
    /// serverID on the row - without one the detail page could not auth.
    private static func syntheticMovieItem(from p: WatchProgress) -> VODDisplayItem? {
        guard let sid = p.serverID, let serverUUID = UUID(uuidString: sid) else { return nil }
        let movie = VODMovie(
            id: p.vodID, name: p.title,
            posterURL: p.posterURL.flatMap { URL(string: $0) }, backdropURL: nil,
            rating: "", plot: "", genre: "", releaseDate: "", duration: "",
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: p.streamURL.flatMap { URL(string: $0) },
            containerExtension: "", serverID: serverUUID)
        return VODDisplayItem(movie: movie)
    }

    /// Resolve the card's artwork, title, and subtitle. For an episode we
    /// look up the parent series (by `seriesID`) so the card shows the
    /// show's poster + name with an "S1:E4 - Episode Title" subtitle,
    /// instead of the episode's own still + title. Movies render as-is.
    private func resolveDisplay(_ p: WatchProgress) -> (poster: String?, title: String, subtitle: String?) {
        // Landscape cards (2026-09): prefer the title's backdrop from the
        // loaded catalog; the progress row only stores the poster.
        if p.vodType == "episode" {
            let show = parentSeries(p)
            let poster = show?.series?.backdropURL?.absoluteString
                ?? show?.posterURL?.absoluteString ?? p.posterURL
            let label = episodeLabel(season: p.seasonNumber, episode: p.episodeNumber)
            if let show {
                let parts = [label, p.title].filter { !$0.isEmpty }
                return (poster, show.name, parts.isEmpty ? nil : parts.joined(separator: " - "))
            }
            // Series not loaded yet: keep the episode title up top, SxEy below.
            return (poster, p.title, label.isEmpty ? nil : label)
        }
        let backdrop = movieItem(p)?.movie?.backdropURL?.absoluteString
        return (backdrop ?? p.posterURL, p.title, nil)
    }

    /// "S1:E4", or "E4" when the season is unknown, or "" when neither is set.
    private func episodeLabel(season: Int, episode: Int) -> String {
        if season > 0 && episode > 0 { return "S\(season):E\(episode)" }
        if episode > 0 { return "E\(episode)" }
        return ""
    }
}

// MARK: - Continue Watching Card (extracted for tvOS @Environment(\.isFocused) support)

private struct ContinueWatchingCard: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let posterURLString: String?
    let title: String
    let subtitle: String?
    let fraction: Double
    var headers: [String: String] = [:]

    // Landscape 16:9 cards (Logan 2026-09-03): backdrop art with the
    // progress bar along the bottom edge, title and subtitle beneath.
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    private let cardWidth: CGFloat = 340
    private let cardHeight: CGFloat = 191
    #else
    private let cardWidth: CGFloat = 200
    private let cardHeight: CGFloat = 112
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottom) {
                // Poster (series poster for episodes, movie poster for movies)
                if let urlStr = posterURLString, let url = URL(string: urlStr) {
                    AuthPosterImage(url: url, headers: headers)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: cardWidth, height: cardHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.cardBackground)
                        .frame(width: cardWidth, height: cardHeight)
                        .overlay {
                            Image(systemName: "film")
                                .scaledFont(.title2)
                                .foregroundColor(Color.contrastText(.textTertiary))
                        }
                }

                // Progress bar
                GeometryReader { geo in
                    VStack {
                        Spacer()
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.white.opacity(0.3))
                                .frame(height: barHeight)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.accentPrimary)
                                .frame(width: geo.size.width * CGFloat(min(fraction, 1.0)), height: barHeight)
                        }
                    }
                }
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            #if os(tvOS)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isFocused ? Color.accentPrimary : .clear, lineWidth: 2.5)
            )
            #endif

            // Title line: series name for episodes, movie title for movies.
            Text(title)
                .scaledFont(titleFont)
                .foregroundColor(titleColor)
                .lineLimit(1)
                .frame(width: cardWidth, alignment: .leading)

            // Subtitle line: "S1:E4 - Episode Title" for episodes.
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .scaledFont(subtitleFont)
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .frame(width: cardWidth, alignment: .leading)
            }
        }
    }

    #if os(tvOS)
    private var titleFont: AerioFont { .labelSmall }
    private var subtitleFont: AerioFont { .system(size: 16, weight: .medium) }
    private var titleColor: Color { isFocused ? .white : .textPrimary }
    private let barHeight: CGFloat = 5
    #else
    private var titleFont: AerioFont { .system(size: 13, weight: .semibold) }
    private var subtitleFont: AerioFont { .system(size: 11) }
    private var titleColor: Color { .textPrimary }
    private let barHeight: CGFloat = 3
    #endif
}

// MARK: - VOD Item Type
enum VODItemType: Codable {
    case movie
    case series
    case episode
}

// MARK: - VOD stream descriptor formatting (v1.8.17)

/// Shared formatting for MEASURED stream properties, so a copy described by
/// the server and one measured during playback read identically.
enum VODStreamFormatting {
    /// Resolution bucket from the real frame size. An upscaled file sold as
    /// "4K" that is actually 1920 wide reads as 1080p here, which is the
    /// entire point of preferring measurements over provider titles.
    static func resolutionLabel(width: Int?, height: Int?) -> String? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        switch max(w, h) {
        case 3200...: return "4K"
        case 2400..<3200: return "1440p"
        case 1800..<2400: return "1080p"
        case 1200..<1800: return "720p"
        case 900..<1200: return "576p"
        default: return "480p"
        }
    }

    /// Codec strings arrive in wildly different forms depending on the
    /// source: a bare ffprobe name from the server ("hevc"), or mpv's full
    /// human description ("h265 / hevc (High Efficiency Video Coding)").
    /// Scan for a known codec anywhere in the string rather than matching the
    /// whole thing, so the picker always shows a short tag instead of a
    /// sentence that pushes the rest of the row off screen.
    private static func normalize(_ raw: String, _ table: [(String, String)]) -> String {
        let hay = raw.lowercased()
        for (needle, label) in table where hay.contains(needle) { return label }
        // Unknown codec: keep the leading token only, never the description.
        let head = hay.split(whereSeparator: { " /(,".contains($0) }).first.map(String.init) ?? hay
        return head.uppercased()
    }

    static func videoCodecLabel(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return normalize(raw, [
            ("hevc", "HEVC"), ("h265", "HEVC"), ("h.265", "HEVC"),
            ("x265", "HEVC"), ("hvc1", "HEVC"), ("hev1", "HEVC"),
            ("av01", "AV1"), ("av1", "AV1"),
            ("vp9", "VP9"),
            ("avc", "H.264"), ("h264", "H.264"), ("h.264", "H.264"),
            ("x264", "H.264"), ("mpeg-4 part 10", "H.264"),
            ("mpeg2", "MPEG-2"), ("mpeg-2", "MPEG-2"),
        ])
    }

    static func audioLabel(codec: String?, channels: Int?) -> String? {
        guard let codec, !codec.isEmpty else { return nil }
        let name = normalize(codec, [
            ("truehd", "TrueHD"),
            ("eac3", "E-AC-3"), ("ec-3", "E-AC-3"), ("e-ac-3", "E-AC-3"),
            ("dolby digital plus", "E-AC-3"),
            ("ac3", "AC-3"), ("ac-3", "AC-3"),
            ("dts", "DTS"),
            ("aac", "AAC"), ("mp4a", "AAC"),
            ("opus", "Opus"),
            ("mp3", "MP3"), ("flac", "FLAC"),
        ])
        switch channels {
        case 8: return "\(name) 7.1"
        case 6: return "\(name) 5.1"
        case 2: return "\(name) 2.0"
        default: return name
        }
    }

    static func bitrateLabel(kbps: Int?) -> String? {
        guard let kbps, kbps > 0 else { return nil }
        return kbps >= 1000
            ? String(format: "%.1f Mbps", Double(kbps) / 1000)
            : "\(kbps) kbps"
    }
}

// MARK: - Learned stream measurements (v1.8.17)

/// What the PLAYER measured while actually playing one provider copy. The
/// upstream panels only publish ffprobe output for some copies (verified on a
/// live server: several report a bitrate and nothing else), so anything we
/// play gets measured on-device and remembered for the picker.
struct VODLearnedStream: Codable, Equatable {
    var width: Int?
    var height: Int?
    var videoCodec: String?
    var audioCodec: String?
    var audioChannels: Int?

    var isEmpty: Bool {
        width == nil && videoCodec == nil && audioCodec == nil
    }
}

/// Remembers per-copy measurements across launches, keyed by the picker's
/// option id (the Dispatcharr relation pk for movies, which is stable and
/// globally unique). Small, disposable cache: losing it only means the
/// picker falls back to whatever the server reported.
enum VODVersionMeasurementStore {
    private static let key = "vod.versionMeasurements.v1"
    private static let maxEntries = 400

    private struct Entry: Codable {
        var stream: VODLearnedStream
        var updatedAt: Date
    }

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }

    static func lookup(optionID: Int) -> VODLearnedStream? {
        load()[String(optionID)]?.stream
    }

    static func record(optionID: Int, stream: VODLearnedStream) {
        guard !stream.isEmpty else { return }
        var all = load()
        // Nothing new to write: avoid a UserDefaults round trip on every
        // stream-info refresh tick.
        if all[String(optionID)]?.stream == stream { return }
        all[String(optionID)] = Entry(stream: stream, updatedAt: Date())
        if all.count > maxEntries {
            let keep = all.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxEntries)
            all = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - Remembered version choice (v1.8.17)

/// Remembers which provider copy the user pinned for a title, so reopening it
/// does not silently fall back to Auto. Keyed by server + item so the same
/// movie on two Dispatcharr servers keeps separate choices, and stores the
/// relation id, which is validated against the current provider list on load
/// (a copy the provider dropped falls back to Auto rather than failing to
/// play).
enum VODVersionSelectionStore {
    private static let key = "vod.versionSelections.v1"
    private static let maxEntries = 500

    private struct Entry: Codable {
        var relationID: Int
        var updatedAt: Date
        /// The provider pins this choice plays with (the `stream_id` and
        /// `m3u_account_id` query of its /proxy/vod/ URL). Recorded since
        /// 2026-11-17 so Resume (Continue Watching and the Movies hero),
        /// which replays a stored URL, can follow the title's version
        /// without a provider fetch. Nil `pinsRecorded` = an entry from
        /// before then, whose pins are unknown.
        var streamID: Int?
        var accountID: Int?
        var pinsRecorded: Bool?
    }

    /// Posted on the main thread whenever a title's choice changes, from
    /// any writer (the detail page's picker, the in-player Switch Version,
    /// the AirPlay version fallback). userInfo["key"] is the storage key.
    /// The detail page listens so its Version row follows a switch made
    /// while it sits under the player (owner 2026-11-17).
    static let didChange = Notification.Name("aerioVODVersionSelectionDidChange")

    private static func load() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func save(_ all: [String: Entry]) {
        var all = all
        if all.count > maxEntries {
            let keep = all.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxEntries)
            all = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func storageKey(serverID: UUID, itemType: String, itemID: String) -> String {
        "\(serverID.uuidString)|\(itemType)|\(itemID)"
    }

    static func selection(forKey key: String) -> Int? {
        load()[key]?.relationID
    }

    /// The account pin of the stored choice, when it was recorded. Episodes
    /// pin by account only, and the in-player rows for an episode are keyed
    /// by account id while the series page keys its rows by relation id.
    static func accountPin(forKey key: String) -> Int? {
        guard let entry = load()[key], entry.pinsRecorded == true else { return nil }
        return entry.accountID
    }

    /// Pass nil to clear (the user chose Auto).
    static func setSelection(_ relationID: Int?, forKey key: String) {
        store(relationID, forKey: key, streamID: nil, accountID: nil, pinsRecorded: false)
    }

    /// Record a choice together with the provider pins it plays with.
    static func setSelection(_ relationID: Int, forKey key: String,
                             streamID: Int?, accountID: Int?) {
        store(relationID, forKey: key, streamID: streamID, accountID: accountID,
              pinsRecorded: true)
    }

    /// Record a choice from the version URL it plays (an in-player switch
    /// or the AirPlay fallback hold only the option's URL).
    static func setSelection(_ relationID: Int, forKey key: String, pinnedBy url: URL) {
        let pins = pins(in: url)
        setSelection(relationID, forKey: key, streamID: pins.streamID, accountID: pins.accountID)
    }

    private static func store(_ relationID: Int?, forKey key: String,
                              streamID: Int?, accountID: Int?, pinsRecorded: Bool) {
        var all = load()
        let before = all[key]
        if let relationID {
            all[key] = Entry(relationID: relationID, updatedAt: Date(),
                             streamID: streamID, accountID: accountID,
                             pinsRecorded: pinsRecorded ? true : nil)
        } else {
            all.removeValue(forKey: key)
        }
        save(all)
        let changed = before?.relationID != relationID
            || before?.streamID != streamID || before?.accountID != accountID
        guard changed else { return }
        debugLog("[VOD-VERSION] title version saved: \(relationID.map(String.init) ?? "auto") (was \(before.map { String($0.relationID) } ?? "auto"), pins \(pinsRecorded ? "recorded" : "none")) for \(key.split(separator: "|").dropFirst().joined(separator: " "))")
        let post = {
            NotificationCenter.default.post(name: didChange, object: nil, userInfo: ["key": key])
        }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }

    static func pins(in url: URL) -> (streamID: Int?, accountID: Int?) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func int(_ name: String) -> Int? {
            items.first { $0.name == name }?.value.flatMap(Int.init)
        }
        return (int("stream_id"), int("m3u_account_id"))
    }

    /// Point a stored Dispatcharr VOD URL (/proxy/vod/movie|episode/<uuid>
    /// [/<session>][?pins]) at the title's chosen version, so Resume plays
    /// the copy the detail page shows (owner 2026-11-17). Auto (no entry)
    /// drops any pins; a recorded choice applies its pins (episodes pin by
    /// account only). Returns nil when the URL already matches, is not a
    /// Dispatcharr VOD URL, or the stored choice predates recorded pins.
    /// A rewritten URL carries a fresh session id: a reused session can be
    /// riding the previous provider (see DispatcharrAPI.mintVODSession).
    static func urlFollowingSelection(_ url: URL, key: String) -> URL? {
        guard !key.isEmpty else { return nil }
        let comps = url.pathComponents
        guard let p = comps.firstIndex(of: "proxy"), p + 3 < comps.count,
              comps[p + 1] == "vod",
              ["movie", "episode"].contains(comps[p + 2]),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let isMovie = comps[p + 2] == "movie"
        let wantStream: Int?
        let wantAccount: Int?
        if let entry = load()[key] {
            guard entry.pinsRecorded == true else { return nil }
            wantStream = isMovie ? entry.streamID : nil
            wantAccount = entry.accountID
        } else {
            wantStream = nil
            wantAccount = nil
        }
        let current = pins(in: url)
        guard current.streamID != wantStream || current.accountID != wantAccount else { return nil }
        let session = "vod_\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
        let kept = Array(comps[1...(p + 3)]) + [session]
        c.path = "/" + kept.joined(separator: "/")
        var query = (c.queryItems ?? []).filter { $0.name != "stream_id" && $0.name != "m3u_account_id" }
        if let wantStream { query.append(URLQueryItem(name: "stream_id", value: String(wantStream))) }
        if let wantAccount { query.append(URLQueryItem(name: "m3u_account_id", value: String(wantAccount))) }
        c.queryItems = query.isEmpty ? nil : query
        return c.url
    }
}

// MARK: - VOD version option (v1.8.17, Dispatcharr Direct Connect only)
/// One playable provider copy of a VOD item, pre-resolved to a proxy URL
/// so the player's Options menu can switch without any API knowledge.
struct VODVersionOption: Identifiable, Equatable, Hashable {
    let id: Int          // provider relation pk (movies) or m3u account id (episodes)
    let label: String    // "Provider · 1080p"
    let url: URL
}

/// One builder for every list of provider copies (the detail page, Continue
/// Watching, and the AirPlay version fallback when the player was handed
/// none), so the URLs and ids match wherever the list was made.
extension VODVersionOption {
    /// Movies: one option per provider relation, pinned by the relation's
    /// stream id and account, keyed by the relation id.
    static func movieOptions(providers: [DispatcharrVODProviderRelation],
                             movieUUID: String,
                             api: DispatcharrAPI,
                             label: (DispatcharrVODProviderRelation) -> String) -> [VODVersionOption] {
        guard !movieUUID.isEmpty else { return [] }
        return providers.compactMap { rel in
            guard let url = api.proxyMovieURL(uuid: movieUUID,
                                              preferredStreamID: rel.streamID.flatMap(Int.init),
                                              m3uAccountID: rel.account.id) else { return nil }
            return VODVersionOption(id: rel.id, label: label(rel), url: url)
        }
    }

    /// Episodes: one option per distinct account (a series relation id does
    /// not address an episode row), keyed by the ACCOUNT id, labeled with
    /// the account name.
    static func episodeOptions(providers: [DispatcharrVODProviderRelation],
                               episodeUUID: String,
                               api: DispatcharrAPI) -> [VODVersionOption] {
        guard !episodeUUID.isEmpty else { return [] }
        var seen = Set<Int>()
        return providers.compactMap { rel in
            guard seen.insert(rel.account.id).inserted,
                  let url = api.proxyEpisodeURL(uuid: episodeUUID,
                                                m3uAccountID: rel.account.id) else { return nil }
            var label = rel.account.name ?? "Source \(rel.account.id)"
            if let note = AVPlayerSupportNote.note(
                containerExtension: rel.containerExtension, videoCodec: nil) {
                label += " · ⚠️ \(note)"
            }
            return VODVersionOption(id: rel.account.id, label: label, url: url)
        }
    }

    /// The Dispatcharr uuid in a /proxy/vod/<kind>/<uuid>[/<session>] URL
    /// (`kind`: "movie" or "episode"), or nil.
    static func proxyUUID(in url: URL, kind: String) -> String? {
        let comps = url.pathComponents
        guard let i = comps.firstIndex(of: kind), i + 1 < comps.count else { return nil }
        let uuid = comps[i + 1]
        return uuid.isEmpty ? nil : uuid
    }
}

/// AVPlayer-engine playability notes for the Version picker. Only
/// DEFINITIVE facts get a note - container extension the server recorded,
/// or a MEASURED video codec - never anything inferred from the
/// provider's advertised title (the "4K:" copy that measured 1080p is why
/// that rule exists). Returns nil when the AVPlayer engine is off: on the
/// mpv engine everything here plays and the note would be noise.
enum AVPlayerSupportNote {
    /// Human-facing note like "AVI isn't supported by AVPlayer", or nil
    /// when nothing definitive disqualifies the copy.
    static func note(containerExtension: String?, videoCodec: String?) -> String? {
        guard PlaybackFeatureFlags.avPlayerRemuxTS else { return nil }
        if let ext = containerExtension?.lowercased(), !ext.isEmpty {
            switch ext {
            case "avi", "divx": return "AVI isn't supported by AVPlayer"
            case "wmv", "asf": return "WMV isn't supported by AVPlayer"
            case "flv": return "FLV isn't supported by AVPlayer"
            case "mpg", "mpeg": return "MPEG-PS isn't supported by AVPlayer"
            default: break
            }
        }
        // Measured codec strings vary by source: server ffprobe gives
        // "mpeg4"; the mpv learn-cache gives full descriptions. Match by
        // substring, and check the more specific names first (a plain
        // "mpeg4" test would also catch "mpeg4/ISO AVC" style strings).
        if let codec = videoCodec?.lowercased(), !codec.isEmpty {
            if codec.contains("avc") || codec.contains("h264") || codec.contains("264")
                || codec.contains("hevc") || codec.contains("h265") || codec.contains("265") {
                return nil
            }
            if codec.contains("mpeg2") || codec.contains("mpeg-2") {
                return "MPEG-2 video isn't supported by AVPlayer"
            }
            if codec.contains("mpeg4") || codec.contains("xvid") || codec.contains("divx")
                || codec.contains("msmpeg4") {
                return "MPEG-4 ASP video isn't supported by AVPlayer"
            }
            if codec.contains("vc1") || codec.contains("vc-1") {
                return "VC-1 video isn't supported by AVPlayer"
            }
            if codec.contains("av1") || codec.contains("av01") {
                // Hardware-dependent (A17 Pro/M-class decode it); the MKV
                // engine passes AV1 through so the device gets to vote.
                return "AV1 may not play on this device"
            }
        }
        return nil
    }
}

/// One label pipeline for EVERY version picker (detail page and the
/// in-player Switch Version rows): account + container, then whatever was
/// MEASURED for that copy (server ffprobe merged with this device's
/// learn-cache), then the AVPlayer support note. Collisions get a
/// positional "(n)". Extracted 2026-08-26: the resume-cover path built
/// its own bare "Account · 4K" labels, so the player rows lacked the
/// quality info the detail picker shows.
enum VODVersionLabeler {
    static func labels(providers: [DispatcharrVODProviderRelation],
                       media: [Int: DispatcharrVODProviderMedia],
                       learned: [Int: VODLearnedStream]) -> [Int: String] {
        func base(_ rel: DispatcharrVODProviderRelation) -> String {
            let l = learned[rel.id]
            let measured = media[rel.id]?.descriptors(mergedWith: l)
                ?? DispatcharrVODProviderMedia.descriptorsForLearnedOnly(l)
            var parts = measured.isEmpty ? [rel.displayLabel] : [rel.displayLabel] + measured
            if let note = AVPlayerSupportNote.note(
                containerExtension: rel.containerExtension,
                videoCodec: media[rel.id]?.videoCodec) {
                parts.append("⚠️ \(note)")
            }
            return parts.joined(separator: " · ")
        }
        var counts: [String: Int] = [:]
        for rel in providers { counts[base(rel), default: 0] += 1 }
        var used: [String: Int] = [:]
        var out: [Int: String] = [:]
        for rel in providers {
            let b = base(rel)
            if counts[b, default: 0] > 1 {
                let n = used[b, default: 0] + 1
                used[b] = n
                out[rel.id] = "\(b) (\(n))"
            } else {
                out[rel.id] = b
            }
        }
        return out
    }
}

// MARK: - VOD Movie (display model, not persisted, fetched on demand)
struct VODMovie: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let posterURL: URL?
    let backdropURL: URL?
    let rating: String
    let plot: String
    let genre: String
    let releaseDate: String
    let duration: String
    let cast: String
    let director: String
    let imdbID: String
    let categoryID: String
    let categoryName: String
    let streamURL: URL?
    let containerExtension: String
    let serverID: UUID

    // v1.6.12: optional metadata used by VODDetailView's external
    // links + a Country meta row. All default empty so existing
    // initializers don't need updating; populated by the Dispatcharr
    // provider-info path in `VODService`.
    var tmdbID: String = ""
    var youtubeTrailer: String = ""
    var country: String = ""

    // v1.8.17 VOD version switching: the Dispatcharr Movie uuid, needed
    // to rebuild /proxy/vod/movie/<uuid>?m3u_account_id=N for a chosen
    // provider copy. Empty for XC/M3U sources (feature hidden there).
    // Default empty so existing initializers don't need updating.
    var dispatcharrUUID: String = ""

    /// Movies tab (2026-09): when the source added this title (XC `added`,
    /// Dispatcharr `created_at`). nil when the source has no such field;
    /// Recently Added hides itself when nothing carries one.
    var addedAt: Date? = nil

    // Computed
    var displayRating: String {
        guard !rating.isEmpty, let r = Double(rating), r > 0 else { return "" }
        return String(format: "%.1f", r)
    }

    var releaseYear: String {
        guard !releaseDate.isEmpty else { return "" }
        return String(releaseDate.prefix(4))
    }
}

// MARK: - VOD Series (display model)
struct VODSeries: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let posterURL: URL?
    let backdropURL: URL?
    let rating: String
    let plot: String
    let genre: String
    let releaseDate: String
    let cast: String
    let director: String
    let categoryID: String
    let categoryName: String
    let serverID: UUID
    var seasons: [VODSeason]
    let episodeCount: Int
    /// Ingest time when the source reports one (Dispatcharr created_at).
    var addedAt: Date? = nil

    // v1.6.12: same TMDB-derived metadata vocabulary as VODMovie,
    // tmdbID drives the "View on TMDB" deep-link, youtubeTrailer
    // drives the trailer button, country shows up in the meta row.
    // Default empty so existing initializers don't need updating;
    // populated by `dispatcharrSeries(...)` (list time) and
    // `dispatcharrSeriesDetail(...)` (provider-info enrichment).
    var tmdbID: String = ""
    var youtubeTrailer: String = ""
    var country: String = ""

    var displayRating: String {
        guard !rating.isEmpty, let r = Double(rating), r > 0 else { return "" }
        return String(format: "%.1f", r)
    }

    var releaseYear: String {
        guard !releaseDate.isEmpty else { return "" }
        return String(releaseDate.prefix(4))
    }
}

// MARK: - VOD Season
struct VODSeason: Identifiable, Hashable, Codable {
    let id: String
    let seasonNumber: Int
    var episodes: [VODEpisode]
}

// MARK: - VOD Episode
struct VODEpisode: Identifiable, Hashable, Codable {
    let id: String
    let seriesID: String
    let title: String
    let seasonNumber: Int
    let episodeNumber: Int
    let plot: String
    let duration: String
    let posterURL: URL?
    let streamURL: URL?
    let containerExtension: String
    let serverID: UUID

    // v1.6.16.x: rich per-episode metadata. All default empty so
    // existing initializers don't need updating; populated by
    // `dispatcharrSeriesDetail(...)` from the Dispatcharr Episode
    // schema fields (`air_date`, `rating`, `tmdb_id`, `imdb_id`)
    // plus `custom_properties.crew` (the per-episode director).
    var airDate: String = ""
    var rating: String = ""
    var tmdbID: String = ""
    var imdbID: String = ""
    var crew: String = ""

    // v1.8.17 VOD version switching: Dispatcharr Episode uuid for
    // /proxy/vod/episode/<uuid>?m3u_account_id=N. Empty for XC sources.
    var dispatcharrUUID: String = ""

    /// Provider episode titles are usually the show's name plus tags
    /// ("A Knight of the Seven Kingdoms (2026) S01E01"). Strips the show
    /// name, season/episode markers and tags; empty when nothing is left,
    /// so the caller can fall back to TMDB's episode name.
    func cleanedTitle(showName: String) -> String {
        var t = VODDisplayItem.strippingQualityPrefix(title)
        let show = VODDisplayItem.cleanDisplayName(showName)
        if !show.isEmpty, t.lowercased().hasPrefix(show.lowercased()) {
            t = String(t.dropFirst(show.count))
        }
        // Whatever follows the show name: "(2026) - S01E01 - Title",
        // "1x01 Title", "- Episode 3: Title". Strip year groups, season /
        // episode markers and separators wherever they sit, then tidy.
        for pattern in [#"\((19|20)\d{2}\)"#, #"(?i)\bS\d{1,2}\s*E\d{1,3}\b"#, #"(?i)\b\d{1,2}x\d{1,3}\b"#,
                        #"(?i)\bepisode\s*\d{1,3}\b"#, #"(?i)\bseason\s*\d{1,2}\b"#] {
            t = t.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        t = t.replacingOccurrences(of: #"^[\s\-:·|)(\[\]]+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[\s\-:·|(\[]+$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        return VODDisplayItem.strippingTrailingYears(t).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "8.0" / "" for nil-or-zero. Same convention as VODMovie /
    /// VODSeries, the UI's empty-rating skip logic stays portable
    /// across all three.
    var displayRating: String {
        guard !rating.isEmpty, let r = Double(rating), r > 0 else { return "" }
        return String(format: "%.1f", r)
    }

    /// Episode air date as locale-short for the row UI. Falls
    /// back to the raw `airDate` string when the input doesn't
    /// parse as `yyyy-MM-dd`. Returns empty when the field is
    /// missing, callers should skip rendering rather than show
    /// a placeholder. v1.6.16.x: formatters are static so a
    /// 1000-episode series doesn't allocate two new
    /// `DateFormatter` instances per row on every SwiftUI body
    /// re-evaluation.
    var displayAirDate: String {
        guard !airDate.isEmpty else { return "" }
        guard let date = Self.airDateParser.date(from: airDate) else { return airDate }
        return Self.airDateDisplay.string(from: date)
    }

    /// Parser for the wire format Dispatcharr emits
    /// (ISO 8601 date, `yyyy-MM-dd`). Pinned to POSIX + UTC so
    /// the parse is deterministic regardless of device locale.
    private static let airDateParser: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// User-facing display formatter. Locale-aware (`.short`
    /// style respects `Locale.current` so US users see
    /// `M/d/yyyy`, UK users see `dd/MM/yyyy`, etc.).
    private static let airDateDisplay: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        return f
    }()
}

// MARK: - VOD Category
struct VODCategory: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    var itemCount: Int = 0
    /// Dispatcharr: M3U account ids this category is enabled on (from
    /// `/api/vod/categories/` m3u_accounts[]). Empty for other sources.
    /// Drives the Filter page's provider tab (Logan 2026-09-04).
    var providerIDs: [Int] = []
}

// MARK: - Library matcher (TMDB title lists -> library rows)

/// Matches TMDB rows (id + title) to library items. Built once off the main
/// thread, then looked up per candidate. Every row is indexed by BOTH its
/// TMDB id (when present) and a cleaned title, so an id-less or mis-id'd
/// row still matches by name. The cleaned title drops quality prefixes
/// ("4K:"), trailing "(YYYY)" groups, punctuation and diacritics: "4K:
/// Deadpool 2 (2018)" and "Deadpool 2" collide (Logan 2026-09-04: Ryan
/// Reynolds matched 2 of 106 credits).
struct LibraryMatcher: Sendable {
    private var byTMDB: [String: VODDisplayItem] = [:]
    private var byTitle: [String: VODDisplayItem] = [:]
    private(set) var idCount = 0

    nonisolated init(_ library: [VODDisplayItem]) {
        for m in library {
            let id = m.movie?.tmdbID ?? m.series?.tmdbID ?? ""
            if !id.isEmpty {
                if byTMDB[id] == nil { byTMDB[id] = m }
                idCount += 1
            }
            let key = LibraryMatcher.cleanTitle(m.name)
            if !key.isEmpty, byTitle[key] == nil { byTitle[key] = m }
        }
    }

    nonisolated func match(tmdbID: String, title: String) -> VODDisplayItem? {
        if !tmdbID.isEmpty, let hit = byTMDB[tmdbID] { return hit }
        return byTitle[LibraryMatcher.cleanTitle(title)]
    }

    nonisolated static func cleanTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Leading quality tags: "4K:", "[HD] ", "UHD - ".
        while true {
            var t = Substring(s)
            if t.first == "[" || t.first == "(" { t = t.dropFirst() }
            guard let tag = ["UHD", "FHD", "4K", "HD", "SD"].first(where: { t.uppercased().hasPrefix($0) }) else { break }
            t = t.dropFirst(tag.count)
            if t.first == "]" || t.first == ")" { t = t.dropFirst() }
            guard let sep = t.first, sep == ":" || sep == "-" || sep == "|" || sep == " " else { break }
            s = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        s = VODDisplayItem.strippingTrailingYears(s)
        s = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        s = s.replacingOccurrences(of: "&", with: " and ")
        let scalars = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }
}

// MARK: - VOD Display Item (unified for search/grid)
struct VODDisplayItem: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let posterURL: URL?
    let rating: String
    let releaseYear: String
    let type: VODItemType
    let serverID: UUID
    // Carry the full model for detail navigation
    let movie: VODMovie?
    let series: VODSeries?

    /// Name for display: provider names often carry one or more trailing
    /// "(YYYY)" groups ("#Horror (2015) (2015)"), and the UI shows the year
    /// on its own meta line, so every trailing year is dropped (Logan
    /// 2026-09-04). The raw `name` stays for matching and search.
    var displayName: String { VODDisplayItem.cleanDisplayName(name) }

    /// TMDB query title: the display name plus its year as "(YYYY)", which
    /// the TMDB lookups turn into a year filter or preference. The year in
    /// the provider name wins (it is what the server matched), then the
    /// row's release year. displayName alone dropped the year, so "#Unknown
    /// (2022)" matched the 2011 film (iPad 2026-11-03).
    var tmdbSearchTitle: String {
        let base = displayName
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var year: String?
        if let r = trimmed.range(of: #"\((19|20)\d{2}\)"#, options: [.regularExpression, .backwards]) {
            year = String(trimmed[r].dropFirst().dropLast())
        } else if releaseYear.count == 4, Int(releaseYear) != nil {
            year = releaseYear
        }
        guard let y = year else { return base }
        return "\(base) (\(y))"
    }

    /// Provider names carry a leading language code ("EN - Title"), trailing
    /// "(YYYY)", region/language groups "(GB)", "(ES)", "(DUAL/ES)",
    /// "(MULTI)" and quality brackets "[1080p]" (Logan 2026-09-04). All of
    /// it is dropped for display; the language tags surface on Details.
    nonisolated static func cleanDisplayName(_ raw: String) -> String {
        PlaylistTitleName.cleanDisplayName(raw)
    }

    /// Language names from the provider name's tags: the leading code and
    /// the trailing "(XX)" / "(DUAL/XX)" groups. Region-looking codes that
    /// are not languages ("GB") are kept as given. Empty when the name has
    /// no tags.
    var languageTags: [String] {
        var codes: [String] = []
        let raw = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = raw.range(of: #"^[A-Z]{2,3}(?=\s*[-:|]\s+)"#, options: .regularExpression) {
            codes.append(String(raw[r]))
        }
        for m in VODDisplayItem.tagRegex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)) {
            guard let g = Range(m.range(at: 1), in: raw) else { continue }
            for part in raw[g].split(separator: "/") {
                let c = String(part)
                if c == "DUAL" || c == "MULTI" { codes.append("Multiple") } else { codes.append(c) }
            }
        }
        var seen = Set<String>()
        return codes.compactMap { c -> String? in
            guard seen.insert(c).inserted else { return nil }
            if c == "Multiple" { return "Multiple audio tracks" }
            let named = Locale.current.localizedString(forLanguageCode: c.lowercased())
            return (named?.isEmpty == false && named!.lowercased() != c.lowercased()) ? named! : c
        }
    }

    nonisolated private static let tagRegex = try! NSRegularExpression(pattern: #"\(([A-Z]{2,5}(?:/[A-Z]{2,5})*)\)"#)

    // Kind-neutral accessors so one library view serves movies and series.
    var categoryName: String? { movie?.categoryName ?? series?.categoryName }
    var addedAt: Date? { movie?.addedAt ?? series?.addedAt }
    var castText: String { movie?.cast ?? series?.cast ?? "" }
    var directorText: String { movie?.director ?? series?.director ?? "" }
    var plotText: String { movie?.plot ?? series?.plot ?? "" }
    var genreText: String { movie?.genre ?? series?.genre ?? "" }
    var durationText: String { movie?.duration ?? "" }
    var backdropURL: URL? { movie?.backdropURL ?? series?.backdropURL }

    /// Drops leading quality tags ("4K:", "[HD] ", "UHD - ") from a
    /// provider name (Logan 2026-09-04). Case of the rest is untouched.
    nonisolated static func strippingQualityPrefix(_ raw: String) -> String {
        PlaylistTitleName.strippingQualityPrefix(raw)
    }

    /// The year a provider appends to a title ("2 Fast 2 Furious (2003)"),
    /// used when the row carries no release date of its own.
    nonisolated static func trailingYear(in raw: String) -> String {
        PlaylistTitleName.trailingYear(in: raw)
    }

    nonisolated static func strippingTrailingYears(_ raw: String) -> String {
        PlaylistTitleName.strippingTrailingYears(raw)
    }

    init(movie: VODMovie) {
        self.id = movie.id
        self.name = movie.name
        self.posterURL = movie.posterURL
        self.rating = movie.displayRating
        self.releaseYear = movie.releaseYear.isEmpty
            ? VODDisplayItem.trailingYear(in: movie.name) : movie.releaseYear
        self.type = .movie
        self.serverID = movie.serverID
        self.movie = movie
        self.series = nil
    }

    init(series: VODSeries) {
        self.id = series.id
        self.name = series.name
        self.posterURL = series.posterURL
        self.rating = series.displayRating
        self.releaseYear = series.releaseYear.isEmpty
            ? VODDisplayItem.trailingYear(in: series.name) : series.releaseYear
        self.type = .series
        self.serverID = series.serverID
        self.movie = nil
        self.series = series
    }
}
import SwiftUI

// MARK: - Hidden VOD titles (v1.8.36)
//
// Long-pressing a movie or show offers Hide, which removes it from every
// on-demand list, shelf and search result. Hidden titles come back through
// the Filter row's "Hidden" category, where the same long-press offers
// Unhide.
//
// Storage: UserDefaults, JSON, keyed by playlist (server UUID) the same way
// VODVersionSelectionStore keys its remembered version choices, because
// everything media related is scoped to the active playlist (Logan
// 2026-08-12) while the rows persist so switching back restores the set.
// One entry per (serverID, type, id); `type` is "movie" or "series",
// matching MoviesView.kindString.
//
// Sync: the whole map rides the App Preferences lane of SyncManager under
// its own key, as a JSON blob older clients simply ignore (payload
// compatible). Every entry carries `hidden` plus `updatedAt`, so the merge
// is entry-wise last writer wins and an unhide is a TOMBSTONE (hidden =
// false with a newer stamp) rather than a missing row. That is what stops
// a device that has been offline since before the unhide from resurrecting
// the hidden title on its next push. Tombstones are pruned after 90 days,
// well past any plausible offline window.

@MainActor
final class HiddenVODStore: ObservableObject {
    static let shared = HiddenVODStore()

    private static let key = "vod.hiddenTitles.v1"
    /// Key inside the SyncManager preferences payload.
    static let syncKey = "vod.hiddenTitles.sync.v1"
    /// Tombstones older than this are dropped on save.
    private static let tombstoneLifetime: TimeInterval = 90 * 24 * 60 * 60

    struct Entry: Codable, Equatable {
        var hidden: Bool
        var updatedAt: Date
    }

    /// serverUUID -> ("movie|123" -> Entry)
    @Published private(set) var entries: [String: [String: Entry]] = [:]

    /// Category visibility, per playlist and kind ("serverUUID|movie").
    /// The Filter list's first row checks this on; until then the Hidden
    /// category pill does not exist, exactly like an unchecked group
    /// (Logan 2026-09-14, Streamer test). Unchecked by default.
    private static let categoryKey = "vod.hiddenCategoryVisible.v1"
    @Published private(set) var categoryVisible: Set<String> = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([String: [String: Entry]].self, from: data) {
            entries = decoded
        }
        categoryVisible = Set(UserDefaults.standard.stringArray(forKey: Self.categoryKey) ?? [])
    }

    /// The defaults key, for the per-profile data swap (ProfileDataStore).
    static var storageKey: String { key }

    /// Re-reads the hidden titles after a profile switch swapped the stored value.
    func reloadFromDefaults() {
        let decoded = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: [String: Entry]].self, from: $0) } ?? [:]
        if decoded != entries { entries = decoded }
    }

    /// Re-reads category visibility after an iCloud pull wrote the key.
    func reloadCategoryVisibility() {
        let v = Set(UserDefaults.standard.stringArray(forKey: Self.categoryKey) ?? [])
        if v != categoryVisible { categoryVisible = v }
    }

    func isCategoryVisible(type: String, serverID: String?) -> Bool {
        guard let serverID else { return false }
        return categoryVisible.contains(Self.entryKey(type: type, id: serverID))
    }

    func setCategoryVisible(_ on: Bool, type: String, serverID: String?) {
        guard let serverID else { return }
        let key = Self.entryKey(type: type, id: serverID)
        if on { categoryVisible.insert(key) } else { categoryVisible.remove(key) }
        UserDefaults.standard.set(Array(categoryVisible).sorted(), forKey: Self.categoryKey)
    }

    nonisolated static func entryKey(type: String, id: String) -> String { "\(type)|\(id)" }

    // MARK: Queries

    func isHidden(_ item: VODDisplayItem) -> Bool {
        isHidden(type: item.type == .series ? "series" : "movie",
                 id: item.id, serverID: item.serverID.uuidString)
    }

    func isHidden(type: String, id: String, serverID: String?) -> Bool {
        guard let serverID else { return false }
        return entries[serverID]?[Self.entryKey(type: type, id: id)]?.hidden ?? false
    }

    /// The hidden entry keys for one playlist, for use off the main actor
    /// (the library derive runs on a detached task).
    func snapshot(serverID: String?) -> Set<String> {
        guard let serverID, let map = entries[serverID] else { return [] }
        return Set(map.filter { $0.value.hidden }.keys)
    }

    /// True when this playlist has at least one hidden title of this kind,
    /// which is what gates the "Hidden" category on the Filter row.
    func hasHidden(type: String, serverID: String?) -> Bool {
        guard let serverID, let map = entries[serverID] else { return false }
        return map.contains { $0.value.hidden && $0.key.hasPrefix(type + "|") }
    }

    // MARK: Mutation

    func toggle(_ item: VODDisplayItem) {
        isHidden(item) ? unhide(item) : hide(item)
    }

    func hide(_ item: VODDisplayItem) {
        setHidden(true, type: item.type == .series ? "series" : "movie",
                  id: item.id, serverID: item.serverID.uuidString)
    }

    func unhide(_ item: VODDisplayItem) {
        setHidden(false, type: item.type == .series ? "series" : "movie",
                  id: item.id, serverID: item.serverID.uuidString)
    }

    func setHidden(_ on: Bool, type: String, id: String, serverID: String?) {
        guard let serverID else { return }
        let entry = Self.entryKey(type: type, id: id)
        var map = entries[serverID] ?? [:]
        guard map[entry]?.hidden != on else { return }
        map[entry] = Entry(hidden: on, updatedAt: Date())
        entries[serverID] = map
        persist()
        // Deliberate user action, same as a favorite: push now rather than
        // waiting out the 60 s preference debounce.
        SyncManager.shared.pushPreferencesImmediate()
    }

    private func persist() {
        pruneTombstones()
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    private func pruneTombstones() {
        let cutoff = Date().addingTimeInterval(-Self.tombstoneLifetime)
        for (server, map) in entries {
            let kept = map.filter { $0.value.hidden || $0.value.updatedAt > cutoff }
            if kept.isEmpty { entries.removeValue(forKey: server) }
            else if kept.count != map.count { entries[server] = kept }
        }
    }

    // MARK: Sync (iCloud KVS, App Preferences lane)

    /// The blob SyncManager puts in the preferences payload. Nil when there
    /// is nothing to say, so the key stays absent on a fresh install.
    func syncBlob() -> Data? {
        // Titles only the media server has stay on this device (ServerOnlyMarks).
        let shared = ServerOnlyMarks.shareableHidden(entries)
        guard !shared.isEmpty else { return nil }
        return try? JSONEncoder().encode(shared)
    }

    /// Entry-wise merge of another device's blob. Newer `updatedAt` wins,
    /// per (server, title), so an unhide made later never loses to an older
    /// device's stale hidden row and vice versa. Per-server scoping is
    /// preserved: entries are merged inside their own server bucket.
    func mergeRemote(_ blob: Data) {
        guard let remote = try? JSONDecoder().decode([String: [String: Entry]].self, from: blob) else { return }
        var changed = false
        for (server, remoteMap) in ServerOnlyMarks.shareableHidden(remote) {
            var local = entries[server] ?? [:]
            for (key, remoteEntry) in remoteMap {
                if let mine = local[key], mine.updatedAt >= remoteEntry.updatedAt { continue }
                local[key] = remoteEntry
                changed = true
            }
            entries[server] = local
        }
        guard changed else { return }
        pruneTombstones()
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    /// One playlist across devices (2026-11-10): a playlist merged into
    /// another hands its hidden titles over, newest per title. Returns the count moved.
    @discardableResult
    func moveServer(from loser: String, to winner: String) -> Int {
        guard loser != winner, let from = entries[loser], !from.isEmpty else { return 0 }
        var into = entries[winner] ?? [:]
        var moved = 0
        for (k, e) in from where (into[k]?.updatedAt ?? .distantPast) < e.updatedAt {
            into[k] = e
            moved += 1
        }
        entries[winner] = into
        entries.removeValue(forKey: loser)
        persist()
        return moved
    }

    /// Pull from iCloud (replace): the cloud blob becomes the whole table.
    /// A nil blob means the cloud has nothing hidden, so local clears, all but the titles only the
    /// media server has: no other device carries those, so they stay (ServerOnlyMarks).
    func replaceWithRemote(_ blob: Data?) {
        var remote: [String: [String: Entry]] = [:]
        if let blob, let decoded = try? JSONDecoder().decode([String: [String: Entry]].self, from: blob) {
            remote = decoded
        }
        entries = ServerOnlyMarks.replacingHidden(local: entries, remote: remote)
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    // MARK: Filtering helpers

    /// Drops hidden titles, or keeps only hidden titles when `onlyHidden`.
    nonisolated static func apply(_ items: [VODDisplayItem],
                                  hiddenKeys: Set<String>,
                                  onlyHidden: Bool) -> [VODDisplayItem] {
        guard onlyHidden || !hiddenKeys.isEmpty else { return items }
        return items.filter { item in
            let key = entryKey(type: item.type == .series ? "series" : "movie", id: item.id)
            return hiddenKeys.contains(key) == onlyHidden
        }
    }

    func visible(_ items: [VODDisplayItem]) -> [VODDisplayItem] {
        guard !entries.isEmpty else { return items }
        return items.filter { !isHidden($0) }
    }
}

// MARK: - Shared long-press row

extension HiddenVODStore {
    /// The Hide / Unhide row shared by every poster long-press menu
    /// (grid, shelves, Continue Watching, search results, Related).
    @ViewBuilder
    static func menuButton(_ item: VODDisplayItem) -> some View {
        let isHidden = HiddenVODStore.shared.isHidden(item)
        Button {
            HiddenVODStore.shared.toggle(item)
        } label: {
            Label(isHidden ? "Unhide" : "Hide",
                  systemImage: isHidden ? "eye" : "eye.slash")
        }
    }
}

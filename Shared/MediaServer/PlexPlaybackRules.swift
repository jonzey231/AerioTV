import Foundation

enum PlexPlayback {
    /// `cannotPlayHere` means the player failed on a container, codec or format it cannot decode;
    /// a network failure is not one. `httpStatus` is the server's answer when there was one (else 0).
    /// Nil means the usual playback error is right. The transcode is tried once.
    static func fixFor(cannotPlayHere: Bool, httpStatus: Int, route: ServerRoute?, alreadyTranscoding: Bool) -> ServerFix? {
        if httpStatus == 401 || httpStatus == 403 { return .explain(refusal(route)) }
        if alreadyTranscoding { return nil }
        return cannotPlayHere ? .useTranscode : nil
    }

    private static func refusal(_ route: ServerRoute?) -> String {
        if route == .remote || route == .relay {
            return "Plex would not play this away from home. It needs a Plex Pass or Remote Watch Pass."
        }
        return "Plex would not play this title. Check that this account can watch it on this server."
    }
}

/// Which episode a show's Play button starts, so nobody has to scroll for it.
enum PlexNextEpisode {
    /// The episode the show's playlist copy plays next. `seenMs`: when an episode of it was last watched, anywhere.
    struct PlaylistNext: Sendable, Equatable {
        let season: Int
        let episode: Int
        let resuming: Bool
        let seenMs: Int64
    }

    /// The episode and whether it continues part way. Nil when there are none. `playlist` wins
    /// while the server has seen nothing newer, so every play button of a show names one episode.
    static func pick(_ episodes: [ServerItem], playlist: PlaylistNext? = nil) -> (item: ServerItem, resuming: Bool)? {
        guard !episodes.isEmpty else { return nil }
        if let playlist, playlist.seenMs >= (episodes.map(\.lastViewedAt).max() ?? 0) * 1000 {
            let same = episodes.filter { $0.season == playlist.season && $0.episode == playlist.episode }
            if same.count == 1 { return (same[0], playlist.resuming) }
        }
        let ordered = episodes.sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
        // The one played last decides, as for a playlist show: itself part way, else the one after it.
        let newest = ordered.indices
            .filter { ordered[$0].lastViewedAt > 0 && (ordered[$0].viewCount > 0 || ordered[$0].viewOffsetMs > 0) }
            .max { (ordered[$0].lastViewedAt, $0) < (ordered[$1].lastViewedAt, $1) }
        if let newest, ordered[newest].viewCount > 0, newest + 1 < ordered.count {
            let after = ordered[newest + 1]
            return (after, after.viewOffsetMs > 0 && after.viewCount == 0)
        }
        // Part way through the most recently played one wins.
        if let part = ordered.filter({ $0.viewOffsetMs > 0 && $0.viewCount == 0 }).max(by: { $0.lastViewedAt < $1.lastViewedAt }) {
            return (part, true)
        }
        // Otherwise the first unwatched one after the last watched; the very first for a new show.
        let lastWatched = ordered.lastIndex(where: { $0.viewCount > 0 }) ?? -1
        let next = ordered.dropFirst(lastWatched + 1).first(where: { $0.viewCount == 0 })
            ?? ordered.first(where: { $0.viewCount == 0 })
            ?? ordered[0]
        return (next, false)
    }
}

/// A playlist episode as its progress row and the up-next queues name it.
struct PlaylistEpisode: Sendable, Equatable {
    let id: String
    let title: String
    let posterURL: String?
    let streamURL: String?
    let season: Int
    let episode: Int
}

/// Moving the playlist's copy of a server title along while the server's copy plays (Android
/// WatchProgressViewModel.savePlaylistCopy and PlaylistEpisode).
enum PlaylistCopyRules {
    struct Place: Sendable, Equatable {
        let positionMs: Int64
        let durationMs: Int64
        let isFinished: Bool
    }

    /// An episode and those after it; `later` is nil when nothing says what follows.
    struct Listed: Sendable, Equatable {
        let episode: PlaylistEpisode
        let later: [PlaylistEpisode]?
    }

    /// The playlist copy's new place, `here` being the saved one. A position only means the same
    /// moment in a copy of the same length: another cut becomes the one being watched, at its own.
    static func moved(_ here: Place?, positionMs: Int64, durationMs: Int64, finished: Bool) -> Place {
        guard let here, here.durationMs > 0, !WatchRules.sameLength(playingMs: here.durationMs, serverMs: durationMs) else {
            return Place(positionMs: positionMs, durationMs: durationMs, isFinished: finished)
        }
        let own = finished ? here.durationMs : (here.isFinished ? 0 : here.positionMs)
        return Place(positionMs: own, durationMs: here.durationMs, isFinished: finished)
    }

    /// Where a server title resumes when its playlist copy was left later than the server saw it; else nil.
    static func resume(_ here: Place, updatedMs: Int64, serverDurationMs: Int64, serverSeenSec: Int64) -> Int64? {
        guard !here.isFinished, here.positionMs > 0, updatedMs > serverSeenSec * 1000,
              WatchRules.sameLength(playingMs: here.durationMs, serverMs: serverDurationMs) else { return nil }
        return here.positionMs
    }

    /// An episode by its number in a show's own list.
    static func find(in show: [PlaylistEpisode], season: Int, episode: Int) -> Listed? {
        guard let at = show.firstIndex(where: { $0.season == season && $0.episode == episode }) else { return nil }
        return Listed(episode: show[at], later: Array(show[(at + 1)...]))
    }

    /// An episode by its number from what was saved of its show: the rows and the episodes queued after them.
    static func find(saved rows: [Listed], season: Int, episode: Int) -> Listed? {
        let row = rows.first { $0.episode.season == season && $0.episode.episode == episode }
        if let row, row.later != nil { return row }
        for other in rows {
            if let queued = find(in: other.later ?? [], season: season, episode: episode) { return queued }
        }
        return row
    }
}

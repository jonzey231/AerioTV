import Foundation

/// Keeps the media servers' watch state in step with what is played from the playlist. A playlist
/// title the server also has keeps its local row and is reported to the server as well, and a
/// newer position on the server is where it resumes. Only the default profile is reported: the
/// server account is one person's. Nothing here runs unless a media server is connected.
@MainActor
final class MediaPlaylistWatch: ObservableObject {
    static let shared = MediaPlaylistWatch()

    private struct Target {
        let ratingKey: String
        let serverDurationMs: Int64
        var episode: WatchedTitle.Episode? = nil
        var lastSent = Date.distantPast
        var marked = false

        /// The playlist's file is not the server's, so a position counts only in a copy as long.
        var title: WatchedTitle {
            WatchedTitle(key: ratingKey, durationMs: serverDurationMs, episode: episode, checksLength: serverDurationMs > 0)
        }
    }

    private struct Seen {
        let ratingKey: String
        let positionMs: Int64
        let durationMs: Int64
        let atSec: Int64
        var watched = false
        var episode: WatchedTitle.Episode? = nil
    }

    struct EpisodeRef {
        let videoId: String
        let season: Int
        let episode: Int
    }

    private static let reportEvery: TimeInterval = 10
    /// A save is the only signal the player gives, so a quiet spell is taken as a stop.
    private static let quietMeansStopped: UInt64 = 15_000_000_000

    private var manager: MediaServerManager { MediaServerManager.shared }
    private var movieLinks: [String: String] = [:]
    private var unknown = Set<String>()
    @Published private var episodes: [String: Seen] = [:]
    private var targets: [String: Target] = [:]
    private var stopTasks: [String: Task<Void, Never>] = [:]

    private var enabled: Bool {
        manager.serverConnected && manager.config.playlistWatch && manager.reportsForCurrentProfile
    }

    // MARK: Linking a playlist title to the server's copy

    private static func year(in title: String) -> Int? { PlaylistServerLink.yearInName(title) }

    private func link(id: String, title: String, year: Int?, tmdb: String?, isMovie: Bool) -> String? {
        // Looked for on each server by itself: the same title on two of them is no doubt about it.
        for server in manager.titleLists(isMovie: isMovie) {
            if let key = PlaylistServerLink.link(id: id, title: title, year: year, tmdb: tmdb, in: server) { return key }
        }
        return nil
    }

    /// A playlist movie's page opened: find the server's copy, if it has one.
    func noteMovie(vodID: String, title: String, releaseYear: String, tmdbId: String?) {
        guard enabled, manager.libraryLoaded, movieLinks[vodID] == nil, !unknown.contains(vodID) else { return }
        let year = Int(releaseYear) ?? Self.year(in: title)
        if let key = link(id: vodID, title: title, year: year, tmdb: tmdbId, isMovie: true) {
            movieLinks[vodID] = key
        } else {
            unknown.insert(vodID)
        }
    }

    /// A playlist show's page opened: read where the server is in its episodes, before one is played.
    func noteSeries(seriesID: String, title: String, releaseYear: String, tmdbId: String?, refs: [EpisodeRef]) {
        guard enabled, manager.libraryLoaded, !refs.isEmpty else { return }
        let year = Int(releaseYear) ?? Self.year(in: title)
        guard let showKey = link(id: seriesID, title: title, year: year, tmdb: tmdbId, isMovie: false) else { return }
        Task { [weak self] in
            guard let self else { return }
            let marks = EpisodeMarks.latest(await self.manager.episodeLists(show: showKey))
            for ref in refs {
                guard let m = marks[EpisodeMarks.key(season: ref.season, episode: ref.episode)] else { continue }
                self.episodes[ref.videoId] = Seen(ratingKey: m.ratingKey, positionMs: m.viewOffsetMs,
                                                  durationMs: m.durationMs, atSec: m.lastViewedAt, watched: m.viewCount > 0,
                                                  episode: WatchedTitle(m).episode)
            }
        }
    }

    /// Whether the server says this account has watched the playlist episode.
    func serverWatched(_ videoId: String) -> Bool { episodes[videoId]?.watched ?? false }

    /// What the server says about a playlist episode, read when its show's page opened, for drawing.
    func serverMark(_ videoId: String) -> ServerMarks.Server? {
        guard let seen = episodes[videoId] else { return nil }
        return ServerMarks.Server(positionMs: seen.positionMs, durationMs: seen.durationMs,
                                  viewCount: seen.watched ? 1 : 0, seenSec: seen.atSec)
    }

    // MARK: Resume

    /// Where to resume: this device's position, or the server's when it is the newer of the two.
    func resume(vodID: String, localMs: Int64?, localUpdatedMs: Int64, localDurationMs: Int64) -> Int64? {
        guard enabled else { return localMs }
        if let seen = episodes[vodID] {
            if localDurationMs > 0, !WatchRules.sameLength(playingMs: localDurationMs, serverMs: seen.durationMs) { return localMs }
            return WatchRules.serverResume(serverOffsetMs: seen.positionMs, serverSeenSec: seen.atSec, localUpdatedMs: localUpdatedMs) ?? localMs
        }
        guard let key = movieLinks[vodID],
              let item = manager.library.lastWatched(movie: key) ?? manager.plexLibraryItem(ratingKey: key) else { return localMs }
        return WatchRules.serverResume(serverOffsetMs: item.viewOffsetMs, serverSeenSec: item.lastViewedAt, localUpdatedMs: localUpdatedMs) ?? localMs
    }

    // MARK: Reporting

    /// A position from the player: the progress row was just saved.
    func saved(vodID: String, title: String, vodType: String, positionMs: Int64, durationMs: Int64, isFinished: Bool) {
        guard enabled, vodType == "movie" || vodType == "episode" else { return }
        if isFinished && positionMs == 0 {
            marked(vodID: vodID, watched: true)
            return
        }
        guard positionMs > 0, durationMs > 0 else { return }
        if vodType == "movie" { noteMovie(vodID: vodID, title: title, releaseYear: "", tmdbId: nil) }
        guard var target = target(for: vodID, vodType: vodType) else { return }
        let title = target.title
        let watched = WatchRules.isWatched(positionMs: positionMs, durationMs: durationMs)
        if watched && !target.marked {
            target.marked = true
            Task { await manager.markWatched(title, watched: true) }
        }
        // With several servers another copy can be as long as this one even when the first is not.
        let sameLength = target.serverDurationMs <= 0 || manager.setUpTags.count > 1 || WatchRules.sameLength(playingMs: durationMs, serverMs: target.serverDurationMs)
        if sameLength && !watched {
            if Date().timeIntervalSince(target.lastSent) >= Self.reportEvery {
                target.lastSent = Date()
                manager.report(title, state: "playing", positionMs: positionMs, durationMs: durationMs)
            }
            stopTasks[vodID]?.cancel()
            stopTasks[vodID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.quietMeansStopped)
                guard !Task.isCancelled, let self else { return }
                self.targets[vodID] = nil
                self.stopTasks[vodID] = nil
                self.manager.report(title, state: "stopped", positionMs: positionMs, durationMs: durationMs)
            }
        }
        targets[vodID] = target
    }

    /// "Mark as Watched" or "Mark as Unwatched" on a playlist title the server also has.
    func marked(vodID: String, watched: Bool) {
        guard enabled else { return }
        unknown.remove(vodID)
        guard let target = target(for: vodID, vodType: episodes[vodID] != nil ? "episode" : "movie") else { return }
        settle(vodID, watched: watched)
        let title = target.title
        Task { await manager.markWatched(title, watched: watched) }
    }

    /// A whole season marked at once: the server's copies of its episodes, in one go.
    func seasonMarked(vodIDs: [String], watched: Bool) {
        guard enabled else { return }
        let titles = vodIDs.compactMap { target(for: $0, vodType: "episode")?.title }
        for id in vodIDs { settle(id, watched: watched) }
        guard !titles.isEmpty else { return }
        Task { await manager.markWatched(titles, watched: watched) }
    }

    /// Nothing more is reported of the last playback, and the position read earlier no longer
    /// holds. The link to the server's copy stays, so the episode can be marked back or played.
    private func settle(_ vodID: String, watched: Bool) {
        targets[vodID] = nil
        stopTasks[vodID]?.cancel()
        stopTasks[vodID] = nil
        guard let seen = episodes[vodID] else { return }
        episodes[vodID] = Seen(ratingKey: seen.ratingKey, positionMs: 0, durationMs: seen.durationMs,
                               atSec: Int64(Date().timeIntervalSince1970), watched: watched, episode: seen.episode)
    }

    private func target(for vodID: String, vodType: String) -> Target? {
        if let t = targets[vodID] { return t }
        if vodType == "episode" {
            guard let seen = episodes[vodID] else { return nil }
            return Target(ratingKey: seen.ratingKey, serverDurationMs: seen.durationMs, episode: seen.episode)
        }
        guard let key = movieLinks[vodID] else { return nil }
        return Target(ratingKey: key, serverDurationMs: manager.plexLibraryItem(ratingKey: key)?.durationMs ?? 0)
    }
}

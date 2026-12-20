import Foundation

/// Keeps the Plex server's watch state in step with what is played from the playlist. A playlist
/// title the server also has keeps its local row and is reported to the server as well, and a
/// newer position on the server is where it resumes. Only the default profile is reported: the
/// server account is one person's. Nothing here runs unless Plex is connected.
@MainActor
final class MediaPlaylistWatch: ObservableObject {
    static let shared = MediaPlaylistWatch()

    private struct Target {
        let ratingKey: String
        let serverDurationMs: Int64
        var lastSent = Date.distantPast
        var marked = false
    }

    private struct Seen {
        let ratingKey: String
        let positionMs: Int64
        let durationMs: Int64
        let atSec: Int64
        var watched = false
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
        manager.plexConnected && manager.config.playlistWatch && manager.reportsForCurrentProfile
    }

    // MARK: Linking a playlist title to the server's copy

    private static func year(in title: String) -> Int? { PlaylistServerLink.yearInName(title) }

    private func link(id: String, title: String, year: Int?, tmdb: String?, in server: [ServerItem]) -> String? {
        PlaylistServerLink.link(id: id, title: title, year: year, tmdb: tmdb, in: server)
    }

    /// A playlist movie's page opened: find the server's copy, if it has one.
    func noteMovie(vodID: String, title: String, releaseYear: String, tmdbId: String?) {
        guard enabled, manager.libraryLoaded, movieLinks[vodID] == nil, !unknown.contains(vodID) else { return }
        let year = Int(releaseYear) ?? Self.year(in: title)
        if let key = link(id: vodID, title: title, year: year, tmdb: tmdbId, in: manager.plexMovies) {
            movieLinks[vodID] = key
        } else {
            unknown.insert(vodID)
        }
    }

    /// A playlist show's page opened: read where the server is in its episodes, before one is played.
    func noteSeries(seriesID: String, title: String, releaseYear: String, tmdbId: String?, refs: [EpisodeRef]) {
        guard enabled, manager.libraryLoaded, !refs.isEmpty else { return }
        let year = Int(releaseYear) ?? Self.year(in: title)
        guard let showKey = link(id: seriesID, title: title, year: year, tmdb: tmdbId, in: manager.plexShows),
              let show = manager.plexShows.first(where: { $0.ratingKey == showKey }) else { return }
        Task { [weak self] in
            guard let self else { return }
            let theirs = await self.manager.episodes(of: show)
            var byNumber: [String: [ServerItem]] = [:]
            for e in theirs { byNumber["\(e.season ?? -1)|\(e.episode ?? -1)", default: []].append(e) }
            for ref in refs {
                guard let match = byNumber["\(ref.season)|\(ref.episode)"], match.count == 1, let m = match.first else { continue }
                self.episodes[ref.videoId] = Seen(ratingKey: m.ratingKey, positionMs: m.viewOffsetMs,
                                                  durationMs: m.durationMs, atSec: m.lastViewedAt, watched: m.viewCount > 0)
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
        guard let key = movieLinks[vodID], let item = manager.plexLibraryItem(ratingKey: key) else { return localMs }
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
        let key = target.ratingKey
        let watched = WatchRules.isWatched(positionMs: positionMs, durationMs: durationMs)
        if watched && !target.marked {
            target.marked = true
            let dur = target.serverDurationMs
            Task { await manager.markWatched(ratingKey: key, durationMs: dur, watched: true) }
        }
        let sameLength = target.serverDurationMs <= 0 || WatchRules.sameLength(playingMs: durationMs, serverMs: target.serverDurationMs)
        if sameLength && !watched {
            if Date().timeIntervalSince(target.lastSent) >= Self.reportEvery {
                target.lastSent = Date()
                Task { await manager.report(ratingKey: key, state: "playing", positionMs: positionMs, durationMs: durationMs) }
            }
            stopTasks[vodID]?.cancel()
            stopTasks[vodID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.quietMeansStopped)
                guard !Task.isCancelled, let self else { return }
                self.targets[vodID] = nil
                self.stopTasks[vodID] = nil
                await self.manager.report(ratingKey: key, state: "stopped", positionMs: positionMs, durationMs: durationMs)
            }
        }
        targets[vodID] = target
    }

    /// "Mark as Watched" or "Mark as Unwatched" on a playlist title the server also has.
    func marked(vodID: String, watched: Bool) {
        guard enabled else { return }
        unknown.remove(vodID)
        guard let target = target(for: vodID, vodType: episodes[vodID] != nil ? "episode" : "movie") else { return }
        targets[vodID] = nil
        stopTasks[vodID]?.cancel()
        stopTasks[vodID] = nil
        // The position read earlier no longer holds.
        episodes[vodID] = nil
        let key = target.ratingKey, dur = target.serverDurationMs
        Task { await manager.markWatched(ratingKey: key, durationMs: dur, watched: watched) }
    }

    private func target(for vodID: String, vodType: String) -> Target? {
        if let t = targets[vodID] { return t }
        if vodType == "episode" {
            guard let seen = episodes[vodID] else { return nil }
            return Target(ratingKey: seen.ratingKey, serverDurationMs: seen.durationMs)
        }
        guard let key = movieLinks[vodID] else { return nil }
        return Target(ratingKey: key, serverDurationMs: manager.plexLibraryItem(ratingKey: key)?.durationMs ?? 0)
    }
}

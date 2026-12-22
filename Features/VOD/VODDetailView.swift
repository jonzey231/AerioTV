import SwiftUI
import SwiftData
import CoreImage
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Series Detail Cache (v1.6.16.x)
//
// In-memory cache for VODSeries detail (seasons + episodes). Lives
// here because VODDetailView is the sole consumer; promoting it to a
// shared store wasn't worth the indirection.
//
// Why this exists: VODDetailView's `.task { await loadDetail() }` is
// auto-cancelled when the view leaves the hierarchy, fine in
// principle. In practice, three things cancel the task before the
// fetch completes:
//   1. iCloud sync arriving mid-fetch and bumping `servers.count`,
//      which re-renders RootView and rebuilds the navigation stack.
//   2. The user backing out and re-opening (impatience: the parallel
//      page fan-out for a 1000-episode series is still seconds of
//      work even on LAN).
//   3. The parent VOD list refilling per-category, mutating the
//      VODDisplayItem upstream.
// Any of those propagates a structured-concurrency cancellation into
// the URLSession data task, which surfaces as
// `NSURLErrorCancelled (-999)` and tanks the entire fetch. Pre-cache
// the user lived through this as "first open never loads, second
// open works in 5s", the second-attempt working was Dispatcharr's
// server-side cache being warm from the cancelled-but-partially-
// completed first attempt.
//
// Solution: spawn the fetch via `Task.detached` so it survives view
// cancellation, then store the result in this static cache. The
// next time any VODDetailView mounts for the same seriesID, the
// cache hit returns instantly. `inFlightTasks` de-dupes concurrent
// requests for the same id (e.g., user double-taps the series row).
@MainActor
private enum SeriesDetailCache {
    /// Successfully-fetched series details, keyed by series id.
    /// Lives for the app's lifetime, fine because the data is
    /// small (a series of N episodes is ~N small structs) and
    /// there's no scenario where stale episode data is meaningfully
    /// wrong (the user can pull-to-refresh or restart the app).
    static var entries: [String: VODSeries] = [:]

    /// In-flight detached fetches, keyed by series id. A second
    /// caller for the same id awaits the first's result instead of
    /// kicking off a parallel duplicate fetch.
    static var inFlightTasks: [String: Task<VODSeries?, Never>] = [:]

    /// Returns cached series detail if present; otherwise spawns a
    /// detached fetch (or joins one already in flight), waits for
    /// it, caches + returns the result. The detached fetch is NOT
    /// cancelled when the view that called this method goes away,
    /// it runs to completion in the background and populates the
    /// cache regardless. The view's await on the result MAY return
    /// early if the view's own `.task` is cancelled, but the cache
    /// will be populated by the time the next view mount checks.
    static func loadIfNeeded(seriesID: String,
                              server: ServerSnapshot,
                              existing: VODSeries?) async -> VODSeries? {
        if let cached = entries[seriesID] {
            #if DEBUG
            debugLog("[VOD-Series-Cache] HIT id=\(seriesID) seasons=\(cached.seasons.count) episodes=\(cached.seasons.reduce(0) { $0 + $1.episodes.count })")
            #endif
            return cached
        }
        if let existingTask = inFlightTasks[seriesID] {
            debugLog("[VOD-Series-Cache] JOIN in-flight id=\(seriesID)")
            return await existingTask.value
        }
        debugLog("[VOD-Series-Cache] MISS, spawning detached fetch id=\(seriesID)")
        // v1.6.16.x: register-before-detach. Pre-fix the assignment
        // `inFlightTasks[id] = task` happened AFTER `Task.detached`,
        // which on a warm cache could complete in <1ms, fast
        // enough that the closure's `inFlightTasks.removeValue`
        // ran before the assignment, leaving a stale completed
        // task permanently in the dict. Net result: small memory
        // leak per series visit. Fixed by capturing the task
        // reference in a holder, registering the holder
        // synchronously, then attaching the detached work.
        // Cleanup compares against the captured holder so a fresh
        // re-entrant fetch (rare but possible if the detached
        // task hasn't finished yet) doesn't accidentally clear
        // the new in-flight registration.
        let task = Task<VODSeries?, Never>.detached {
            do {
                let result = try await VODService.fetchSeriesDetail(seriesID: seriesID,
                                                                     from: server,
                                                                     existing: existing)
                await MainActor.run {
                    // Only clear OUR own in-flight registration.
                    if SeriesDetailCache.inFlightTasks[seriesID] != nil {
                        SeriesDetailCache.inFlightTasks.removeValue(forKey: seriesID)
                    }
                    if let result, !result.seasons.isEmpty {
                        // v1.6.16.x: only cache results that actually
                        // have episode data. Pre-fix this branch
                        // accepted empty results (seasons=0), which
                        // permanently locked the user out of ever
                        // loading episodes for a series whose first
                        // fetch returned empty (Dispatcharr
                        // intermittent state, account-filter mismatch,
                        // etc.), the next mount would short-circuit
                        // on the cache hit and never re-query. Empty
                        // responses now bypass the cache entirely so
                        // every fresh open re-tries the network.
                        SeriesDetailCache.entries[seriesID] = result
                        #if DEBUG
                        debugLog("[VOD-Series-Cache] STORED id=\(seriesID) seasons=\(result.seasons.count) episodes=\(result.seasons.reduce(0) { $0 + $1.episodes.count })")
                        #endif
                    } else if result != nil {
                        debugLog("[VOD-Series-Cache] NOT storing empty result id=\(seriesID) seasons=0, next open will re-fetch")
                    } else {
                        debugLog("[VOD-Series-Cache] detached fetch returned nil id=\(seriesID)")
                    }
                }
                return result
            } catch {
                await MainActor.run {
                    SeriesDetailCache.inFlightTasks.removeValue(forKey: seriesID)
                    debugLog("[VOD-Series-Cache] detached fetch FAILED id=\(seriesID) error=\(error)")
                }
                return nil
            }
        }
        inFlightTasks[seriesID] = task
        return await task.value
    }
}

/// Single entry point for wiping both On Demand detail caches, called by
/// `VODStore.beginDisplaying` when the active playlist changes.
///
/// Both caches are keyed by the provider's own item id, and those ids collide
/// across playlists: two panels each number their first series "1". Without a
/// wipe, opening a series on the new playlist could hit the OLD playlist's
/// cached entry and render another show's seasons and episodes. The caches
/// were designed to live for the app's lifetime, which is correct within one
/// playlist and wrong the moment the user switches.
@MainActor
enum VODDetailCaches {
    static func reset() {
        let seriesCount = SeriesDetailCache.entries.count
        let movieCount = MovieDetailCache.entries.count
        SeriesDetailCache.inFlightTasks.values.forEach { $0.cancel() }
        SeriesDetailCache.inFlightTasks.removeAll()
        SeriesDetailCache.entries.removeAll()
        MovieDetailCache.inFlightTasks.values.forEach { $0.cancel() }
        MovieDetailCache.inFlightTasks.removeAll()
        MovieDetailCache.entries.removeAll()
        debugLog("🎬 VODDetailCaches: reset for playlist switch, dropped \(movieCount) movie and \(seriesCount) series detail entries")
    }
}

// MARK: - Movie Detail Cache (v1.6.16.x)
//
// Same shape as `SeriesDetailCache` above, ported because the
// movie path has the same view-cancellation exposure: iCloud sync
// churn, ancestor re-renders, and back-out + reopen all cancel
// the view's `.task`, which propagates structured-concurrency
// cancellation into the URLSession data task and aborts the
// `provider-info` fetch. Failure mode for movies was milder than
// series (the slim list-time preview kept rendering, just without
// rich plot/cast/director/backdrop) but the user still paid the
// scrape cost on every re-open. With this cache, every successful
// fetch makes subsequent opens instant for the rest of the app
// session.
@MainActor
private enum MovieDetailCache {
    static var entries: [String: VODMovie] = [:]
    static var inFlightTasks: [String: Task<VODMovie?, Never>] = [:]

    static func loadIfNeeded(existing: VODMovie,
                              server: ServerSnapshot) async -> VODMovie? {
        let movieID = existing.id
        if let cached = entries[movieID] {
            debugLog("[VOD-Movie-Cache] HIT id=\(movieID)")
            return cached
        }
        if let existingTask = inFlightTasks[movieID] {
            debugLog("[VOD-Movie-Cache] JOIN in-flight id=\(movieID)")
            return await existingTask.value
        }
        debugLog("[VOD-Movie-Cache] MISS, spawning detached fetch id=\(movieID)")
        // See `SeriesDetailCache.loadIfNeeded` for the
        // register-before-cleanup ordering rationale. Same shape
        // here for symmetry.
        let task = Task<VODMovie?, Never>.detached {
            let result = await VODService.fetchMovieDetail(existing: existing, from: server)
            await MainActor.run {
                if MovieDetailCache.inFlightTasks[movieID] != nil {
                    MovieDetailCache.inFlightTasks.removeValue(forKey: movieID)
                }
                // `fetchMovieDetail` returns the existing movie
                // unchanged on failure; cache only when we got a
                // genuinely-richer object back so a transient
                // failure doesn't lock the user out of getting
                // enriched data on the next open.
                if result != existing {
                    MovieDetailCache.entries[movieID] = result
                    debugLog("[VOD-Movie-Cache] STORED id=\(movieID)")
                } else {
                    debugLog("[VOD-Movie-Cache] NOT storing, fetch returned existing unchanged id=\(movieID)")
                }
            }
            return result
        }
        inFlightTasks[movieID] = task
        return await task.value
    }
}

// MARK: - VOD Detail View (Movie or Series)
#if os(tvOS)
/// Clears any leftover `additionalSafeAreaInsets` on the active window's
/// root controller. The VOD player is presented as a full-screen cover
/// whose `ignoresSafeArea` content can leave the root with a negative or
/// collapsed top inset on tvOS, which pulls the tab bar up into the
/// overscan and stays stuck until the app is relaunched. Resetting it
/// forces the true title-safe inset to be re-read on the next layout pass.
@MainActor
private func aerioRestoreRootSafeAreaInsets() {
    for scene in UIApplication.shared.connectedScenes {
        guard let windowScene = scene as? UIWindowScene else { continue }
        for window in windowScene.windows {
            guard let root = window.rootViewController else { continue }
            if root.additionalSafeAreaInsets != .zero {
                root.additionalSafeAreaInsets = .zero
            }
            root.view.setNeedsLayout()
        }
    }
}
#endif

struct VODDetailView: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @Environment(\.aerioTextScale) private var textScale
    let item: VODDisplayItem
    @Query private var servers: [ServerConnection]
    /// Every episode-typed `WatchProgress` row. Filtered in memory by
    /// `seriesID == item.id` inside `progressByEpisodeID`. v1.6.8:
    /// drives the "Currently Watching" / "Watched" pill on each
    /// episode row so users arriving at the series detail page (for
    /// example from a tvOS Top Shelf deep-link after cross-device
    /// sync) can see at a glance which episode they were in the
    /// middle of. SwiftData `#Predicate` can capture primitives from
    /// the surrounding scope, but binding `seriesID` at query-init
    /// time would require a custom `init` just to reassign
    /// `_watchProgress`; the episode-count fits comfortably in
    /// memory so we take the simpler filter-on-read path.
    @Query(filter: #Predicate<WatchProgress> { $0.vodType == "episode" })
    private var allEpisodeProgress: [WatchProgress]
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var playlistWatch = MediaPlaylistWatch.shared
    @ObservedObject private var mediaServer = MediaServerManager.shared
    /// What Plex and the request server add to this page.
    @StateObject private var titleSources = PlaylistTitleSources()
    @State private var watchlisted = false
    /// The request page, opened from Get on Plex.
    @State private var requestPage: SeerrTitle?
    @State private var plexPlaying: PlexPlayTarget?
    /// A title only a media server has: the server's record of it, read when the page opens.
    @State private var serverTitle: ServerItem?
    /// That show's episodes on its server, by global key: where each plays from and the server's
    /// place in it. Held on this page only (ServerShowSource).
    @State private var serverEpisodes: [String: ServerItem] = [:]
    /// The show's server did not answer for its episodes: said so, with Retry, rather than none shown.
    @State private var serverEpisodesFailed = false
    /// A server-only show's record on the request server, for Request Missing Seasons.
    @State private var serverSeerrDetail: SeerrDetail?
    @State private var serverRequestNote: String?
    /// Set once the person picks a season, so a late resume target does not move them off it.
    @State private var seasonPicked = false
    /// The season whose marks are about to go, while the person is asked.
    @State private var seasonToClear: VODSeason?
    /// The phone's synopsis opened past four lines.
    @State private var plotExpanded = false
    #if os(iOS)
    @Environment(\.openURL) private var openURL
    #endif

    /// For a title only a media server has (a stand-in, ServerShowSource): its global key. Nil for
    /// a playlist title.
    private var serverKey: String? { ServerShowSource.key(id: item.id, serverID: item.serverID.uuidString) }
    /// The server of a title only it has, as play buttons name it.
    private var serverTag: String? { serverKey.map(ServerRef.tag(of:)) }

    /// A play button always says where it plays from.
    private func playLabel(_ plain: String) -> String {
        "\(plain) from \(serverKey.map(ServerRef.label(of:)) ?? "Playlist")"
    }

    /// The episode the primary button plays: the newest unfinished
    /// progress row of this series; if the newest row is finished, the
    /// episode after it; else the first episode. `resuming` says whether a
    /// saved position applies; `seenMs` when an episode was last watched, 0 for never.
    private var tvSeriesTarget: (episode: VODEpisode, resuming: Bool, label: String, seenMs: Int64)? {
        guard let series = fullSeries else { return nil }
        let ordered = series.seasons
            .sorted { $0.seasonNumber < $1.seasonNumber }
            .flatMap { $0.episodes.sorted { $0.episodeNumber < $1.episodeNumber } }
        guard !ordered.isEmpty else { return nil }
        // This device's rows with Plex's newer marks laid over them, so a show watched in Plex
        // resumes where Plex left off.
        let marks = progressByEpisodeID
        let newest = ordered.indices.compactMap { i in marks[ordered[i].id].map { (i, $0) } }
            .max { ($0.1.updatedMs, $0.0) < ($1.1.updatedMs, $1.0) }
        let seenMs = newest?.1.updatedMs ?? 0
        if let newest {
            let (idx, mark) = newest
            if !mark.isFinished {
                let ep = ordered[idx]
                return (ep, true, "Resume S\(ep.seasonNumber) E\(ep.episodeNumber)", seenMs)
            }
            if idx + 1 < ordered.count {
                let ep = ordered[idx + 1]
                return (ep, false, "Play S\(ep.seasonNumber) E\(ep.episodeNumber)", seenMs)
            }
        }
        let ep = ordered[0]
        return (ep, false, "Play S\(ep.seasonNumber) E\(ep.episodeNumber)", seenMs)
    }

    /// Starts this page's title when "Play from Playlist" was pressed on another page.
    private func autoPlayIfAsked() async {
        guard MediaAutoPlay.pendingID == item.id else { return }
        MediaAutoPlay.pendingID = nil
        if item.type == .movie, serverKey != nil {
            if let copy = serverTitle { plexPlaying = PlexPlayTarget(item: copy, startMs: movieResumeMs) }
        } else if item.type == .movie {
            guard let movie = fullMovie ?? item.movie,
                  let url = versionedMovieURL(movie) ?? movie.streamURL else { return }
            await resolveAndLaunch(url: url, title: VODDisplayItem.strippingTrailingYears(movie.name))
        } else if let target = tvSeriesTarget {
            playEpisode(target.episode)
        }
    }

    // MARK: - Title header
    //
    // The same parts on every movie and show page (Android TitleDetailParts): where it plays from
    // as badges, a play button per source, then the round actions (phone) or the row beside the
    // play buttons and More (TV). Ported from the Android app, 2026-12-18.

    private var titleName: String { VODDisplayItem.strippingTrailingYears(item.name) }
    private var titleYear: Int? { Int(item.releaseYear) }
    private var titleTMDBID: String? {
        let raw = item.type == .movie ? (fullMovie ?? item.movie)?.tmdbID : (fullSeries ?? item.series)?.tmdbID
        return (raw?.isEmpty ?? true) ? nil : raw
    }
    /// Plex's copy of this title, when Plex is connected and has it.
    private var plexCopy: ServerItem? {
        if let serverKey { return serverTitle ?? mediaServer.library.find(serverKey, isMovie: item.type == .movie) }
        return mediaServer.plexCopy(isMovie: item.type == .movie, title: titleName, year: titleYear, tmdbId: titleTMDBID)
    }
    private var movieResumeMs: Int64 {
        if serverKey != nil { return serverTitle.map(ServerShowSource.resumeMs) ?? 0 }
        return Int64(WatchProgressManager.getResumePosition(vodID: item.id, serverID: item.serverID.uuidString) ?? 0)
    }
    private var movieDurationMs: Int64 {
        let local = Int64(WatchProgressManager.snapshot(vodID: item.id, serverID: item.serverID.uuidString)?.durationMs ?? 0)
        return local > 0 ? local : (plexCopy?.durationMs ?? 0)
    }
    /// The show has been started: here, or for a server-only show on its server.
    private var isWatching: Bool {
        serverKey != nil ? serverEpisodes.values.contains { $0.viewCount > 0 || $0.viewOffsetMs > 0 } : !seriesProgressRows.isEmpty
    }
    /// This show's progress rows on this device.
    private var seriesProgressRows: [WatchProgress] {
        guard item.type == .series else { return [] }
        return allEpisodeProgress.filter { $0.seriesID == item.id }
    }

    /// Year, runtime (movies) and the first genre.
    private var detailMeta: [String] {
        var parts: [String] = []
        if !mergedYear.isEmpty { parts.append(mergedYear) }
        if item.type == .movie, !mergedRuntime.isEmpty { parts.append(mergedRuntime) }
        if let g = mergedGenre.components(separatedBy: CharacterSet(charactersIn: ",/|")).first?
            .trimmingCharacters(in: .whitespaces), !g.isEmpty { parts.append(g) }
        return parts
    }
    /// One decimal, like the grid card: a provider sends "4.333".
    private var detailRating: String? {
        let r = mergedRating
        guard !r.isEmpty else { return nil }
        return Double(r).map { String(format: "%.1f", $0) } ?? r
    }
    private var ratingIsTMDB: Bool { !(tmdbDetails?.voteAverage ?? "").isEmpty || art.rating(for: item) != nil }

    private var detailBadges: [String] {
        var badges = [DetailCopy.sourceBadge(onServer: plexCopy != nil, inPlaylist: serverKey == nil)]
        if let action = titleSources.requestAction, let status = DetailCopy.statusBadge(action) { badges.append(status) }
        return badges
    }

    private var detailStatus: DetailStatus? {
        titleSources.requestAction.flatMap { DetailCopy.statusCard($0, now: Date()) }
    }

    /// The title on every server that has it, in the order servers are offered. A server-only
    /// title's own copy is left out: the page itself is that copy.
    private var serverCopies: [ServerItem] {
        let all = plexCopy.map { mediaServer.copies(of: $0) } ?? []
        guard let serverTag else { return all }
        return all.filter { ServerRef.tag(of: $0.ratingKey) != serverTag }
    }

    private var detailPlays: [DetailPlay] {
        var plays: [DetailPlay] = []
        if item.type == .movie, serverKey != nil {
            let resume = movieResumeMs
            let duration = movieDurationMs
            plays.append(DetailPlay(
                label: serverTitle == nil ? "Loading…" : playLabel(resume > 0 ? "Resume" : "Play"),
                detail: resume > 0 ? DetailCopy.timeLeft(positionMs: resume, durationMs: duration) : nil,
                progress: resume > 0 ? DetailCopy.progress(positionMs: resume, durationMs: duration) : nil
            ) {
                if let copy = serverTitle { plexPlaying = PlexPlayTarget(item: copy, startMs: resume) }
            })
            for copy in serverCopies {
                let resuming = copy.viewOffsetMs > 0 && copy.viewCount == 0
                plays.append(DetailPlay(
                    label: PlaySourceLabel.resume(server: ServerRef.label(of: copy.ratingKey), positionMs: copy.viewOffsetMs),
                    detail: resuming ? DetailCopy.timeLeft(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil,
                    progress: resuming ? DetailCopy.progress(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil
                ) { plexPlaying = PlexPlayTarget(item: copy, startMs: copy.viewOffsetMs) })
            }
        } else if item.type == .movie {
            let movie = fullMovie ?? item.movie
            let url = movie.flatMap { versionedMovieURL($0) ?? $0.streamURL }
            let resume = movieResumeMs
            let duration = movieDurationMs
            plays.append(DetailPlay(
                label: isResolvingURL ? "Loading…" : playLabel(resume > 0 ? "Resume" : "Play"),
                detail: resume > 0 ? DetailCopy.timeLeft(positionMs: resume, durationMs: duration) : nil,
                progress: resume > 0 ? DetailCopy.progress(positionMs: resume, durationMs: duration) : nil
            ) {
                // GH #63 diagnosis: log EVERY press so a silent guard-return is
                // distinguishable from focus never reaching the button.
                debugLog("[VOD-Play] pressed url=\(url?.absoluteString ?? "NIL") resolving=\(isResolvingURL)")
                guard let url, let movie, !isResolvingURL else { return }
                Task { await resolveAndLaunch(url: url, title: VODDisplayItem.strippingTrailingYears(movie.name)) }
            })
            for copy in serverCopies {
                let resuming = copy.viewOffsetMs > 0 && copy.viewCount == 0
                plays.append(DetailPlay(
                    label: PlaySourceLabel.resume(server: ServerRef.label(of: copy.ratingKey), positionMs: copy.viewOffsetMs),
                    detail: resuming ? DetailCopy.timeLeft(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil,
                    progress: resuming ? DetailCopy.progress(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil
                ) { plexPlaying = PlexPlayTarget(item: copy, startMs: copy.viewOffsetMs) })
            }
        } else {
            let target = tvSeriesTarget
            if let target {
                plays.append(DetailPlay(label: playLabel(target.label)) { playEpisode(target.episode) })
            } else if usesTVMovieLayout {
                // TV keeps a button to stand on while the episodes load.
                plays.append(DetailPlay(label: isLoadingDetail ? "Loading…" : playLabel("Play")) {})
            }
            // Every button names one episode, whichever copy was watched last.
            let playlistNext = target.map {
                PlexNextEpisode.PlaylistNext(season: $0.episode.seasonNumber, episode: $0.episode.episodeNumber,
                                             resuming: $0.resuming, seenMs: $0.seenMs)
            }
            // A server-only show's own server is the button above.
            for next in titleSources.serverNext(playlist: playlistNext) where ServerRef.tag(of: next.item.ratingKey) != serverTag {
                let ep = next.item
                plays.append(DetailPlay(
                    label: "\(next.resuming ? "Resume" : "Play") S\(ep.season ?? 0) E\(ep.episode ?? 0) from \(ServerRef.label(of: ep.ratingKey))"
                ) { plexPlaying = PlexPlayTarget(item: ep, startMs: ep.viewOffsetMs) })
            }
        }
        return plays
    }

    private var trailerLink: URL? {
        trailerURL(from: fullMovie?.youtubeTrailer ?? fullSeries?.youtubeTrailer ?? "")
    }
    private var tmdbLink: URL? {
        tmdbURL(from: titleTMDBID ?? "", type: item.type)
    }

    /// A trailer or the TMDB page: a QR code on TV (no browser there), the browser elsewhere.
    private func openDetailLink(_ url: URL, trailer: Bool) {
        #if os(tvOS)
        qrLink = trailer
            ? QRLink(id: "trailer", title: "Trailer", subtitle: "Scan with your phone to watch the trailer on YouTube.",
                     icon: "play.rectangle.fill", url: url)
            : QRLink(id: "tmdb", title: "View on TMDB", subtitle: "Scan with your phone to view this title on TMDB.",
                     icon: "info.circle.fill", url: url)
        #else
        openURL(url)
        #endif
    }

    /// The actions every playlist title page offers, in the order they appear.
    private var detailActions: [DetailAction] {
        var list: [DetailAction] = []
        list.append(DetailAction(label: watchlisted ? "On Watchlist" : "Watchlist",
                                 icon: watchlisted ? .watchlistOn : .watchlistAdd, tvRow: true) {
            WatchlistManager.toggle(item)
            watchlisted = WatchlistManager.contains(item)
        })
        if item.type == .series {
            for copy in serverCopies {
                list.append(DetailAction(label: "Episodes on \(ServerRef.label(of: copy.ratingKey))", icon: .episodes) {
                    pushDetail(ServerTitleItems.item(copy))
                })
            }
        }
        if serverKey != nil, mediaServer.mayRequest, let d = serverSeerrDetail, d.seasons.contains(where: { $0.requestable }) {
            list.append(DetailAction(label: "Request Missing Seasons", icon: .request, accent: true, tvRow: true) {
                Task { await requestMissingSeasons(d) }
            })
        }
        if titleSources.requestAction == .request, mediaServer.mayRequest, let title = titleSources.requestTitle {
            list.append(DetailAction(label: DetailCopy.getOnServer, icon: .request, accent: true, tvRow: true) {
                requestPage = title
            })
        }
        if let url = trailerLink {
            list.append(DetailAction(label: "Trailer", icon: .trailer) { openDetailLink(url, trailer: true) })
        }
        if item.type == .movie {
            if movieResumeMs > 0, serverKey != nil {
                list.append(DetailAction(label: "Start Over", icon: .startOver) {
                    if let copy = serverTitle { plexPlaying = PlexPlayTarget(item: copy, startMs: 0, fromStart: true) }
                })
            } else if movieResumeMs > 0 {
                list.append(DetailAction(label: "Start Over", icon: .startOver) {
                    let movie = fullMovie ?? item.movie
                    guard let movie, let url = versionedMovieURL(movie) ?? movie.streamURL, !isResolvingURL else { return }
                    Task { await resolveAndLaunch(url: url, title: VODDisplayItem.strippingTrailingYears(movie.name), fromStart: true) }
                })
            }
        } else if let target = tvSeriesTarget, target.resuming {
            list.append(DetailAction(label: "Start Over", icon: .startOver) { playEpisode(target.episode, fromStart: true) })
        }
        if versionProviders.count > 1 {
            let current = selectedVersion.map { label(for: $0) } ?? "Auto"
            list.append(DetailAction(label: "Version: \(current)", icon: .version) { versionPickerPresented = true })
        }
        if let url = tmdbLink {
            list.append(DetailAction(label: "View on TMDB", icon: .info) { openDetailLink(url, trailer: false) })
        }
        if let remove = removeFromContinue {
            list.append(DetailAction(label: "Remove from Continue Watching", icon: .remove, danger: true, action: remove))
        }
        return list
    }

    /// Takes this title off Continue Watching, here and for the servers' copies. Nil when it is not there.
    private var removeFromContinue: (() -> Void)? {
        let copy = plexCopy
        if item.type == .movie {
            let onPlex = copy.map { mediaServer.isInContinue(movie: $0.ratingKey) } ?? false
            guard movieResumeMs > 0 || onPlex else { return nil }
            return {
                WatchProgressManager.delete(vodID: item.id, serverID: item.serverID.uuidString)
                if let copy, onPlex { mediaServer.hideFromContinue(movie: copy.ratingKey, lastViewedAt: copy.lastViewedAt) }
                refocusFirstButton()
            }
        }
        let rows = seriesProgressRows
        let onPlex = copy.map { mediaServer.isInContinue(show: $0.ratingKey) } ?? false
        guard rows.contains(where: { !$0.isFinished }) || onPlex else { return nil }
        // Read before any row goes: a deleted row cannot be read.
        let keys = rows.map { (vodID: $0.vodID, serverID: $0.serverID) }
        return {
            for key in keys { WatchProgressManager.delete(vodID: key.vodID, serverID: key.serverID) }
            if let copy, onPlex { mediaServer.hideFromContinue(show: copy.ratingKey, lastViewedAt: copy.lastViewedAt) }
            refocusFirstButton()
        }
    }

    private func refocusFirstButton() {
        #if os(tvOS)
        playFocused = true
        #endif
    }

    /// Reloads what Plex and the request server add whenever the library or a request moves on.
    private var titleSourcesKey: String {
        let requests = mediaServer.openRequests.map { "\($0.title.key)\($0.percent ?? -1)" }.joined(separator: ",")
        return "\(titleTMDBID ?? "")|\(mediaServer.libraryLoaded)|\(mediaServer.plexMovies.count)|\(mediaServer.plexShows.count)|\(mediaServer.severalRead)|\(requests)|\(isWatching)"
    }

    private func loadTitleSources() async {
        await titleSources.load(isMovie: item.type == .movie, title: titleName, year: titleYear,
                                tmdbId: titleTMDBID, watching: isWatching)
    }

    #if os(iOS)
    /// Phone and iPad: the poster hero, the play buttons and the round actions.
    private var phoneHeader: some View {
        DetailPhoneHeader(
            backdrop: DetailArt(url: detailBackdropURL ?? detailPosterURL, headers: serverHeaders(for: detailBackdropURL ?? detailPosterURL), fromPlaylist: true),
            poster: DetailArt(url: detailPosterURL, headers: serverHeaders(for: detailPosterURL), fromPlaylist: true),
            title: item.displayName, meta: detailMeta, rating: detailRating,
            ratingLabel: ratingIsTMDB ? "TMDB" : nil, badges: detailBadges,
            plays: detailPlays, status: detailStatus, actions: detailActions)
    }
    #endif
    @State private var fullMovie: VODMovie?
    @State private var fullSeries: VODSeries?
    /// TMDB poster fallback when the provider gave this VOD item no
    /// artwork (opt-in; Settings > App Behaviors > Program Posters).
    @State private var tmdbPosterURL: URL?
    /// True once the TMDB lookup has run to completion (hit or miss), so
    /// the source note can tell "still searching" from "searched, none".
    @State private var tmdbLookupDone = false
    /// TMDB text-metadata backfill (Android parity): fetched once per
    /// screen entry when the server AND provider-info leave any of
    /// plot/genre/cast/director blank. Server values always win; TMDB
    /// only fills the holes, so fully-described libraries never hit TMDB.
    @State private var tmdbDetails: TMDBDetails?
    /// Structured credits driving the Cast & Crew photo strip. NOT gated
    /// on missing metadata: servers only ever send comma-separated name
    /// strings, so headshots always need TMDB. Nil when the opt-in or
    /// key is absent, and the strip simply does not render.
    @State private var tmdbCredits: TMDBCredits?
    /// Non-nil presents the person bio sheet.
    @State private var bioPerson: TMDBPerson?
    /// Non-nil pushes that title's detail (Known For deep-link). A plain
    /// push, so Back returns to THIS title with the bio sheet closed.
    @State private var knownForPush: VODDisplayItem?
    /// Root-path push handler (Movies tab). When present, nested pushes go
    /// through the owning NavigationStack's path instead of this view's
    /// navigationDestination(item:), which hangs on duplicate values.
    @Environment(\.vodPushHandler) private var vodPushHandler

    private func pushDetail(_ pushed: VODDisplayItem) {
        if let vodPushHandler { vodPushHandler.push(pushed) } else { knownForPush = pushed }
    }
    #if os(tvOS)
    /// Anchors initial focus to the movie Play button. When the async TMDB
    /// cast strip realises a beat after open, its `.card` buttons (the
    /// system's preferred focus style) steal focus from Play. prefersDefault
    /// Focus + resetFocus is NOT enough on tvOS (a single focus write is
    /// dropped while the new row lays out, per ChannelListView), so Play is
    /// bound to this @FocusState and driven in a short retry loop when
    /// credits arrive.
    @Namespace private var detailFocusNS
    @Environment(\.resetFocus) private var resetFocus
    @FocusState private var playFocused: Bool
    #endif
    @State private var selectedSeason: Int = 0
    @State private var playingURL: IdentifiableURL?
    @State private var playingTitle = ""
    @State private var playingHeaders: [String: String] = [:]
    @State private var playingVodID: String = ""       // movie.id or episode.id depending on context
    @State private var playingVodType: String = "movie" // "movie" or "episode"
    @State private var playingPosterURL: String?       // episode poster overrides series poster when playing an episode
    @State private var isLoadingDetail = false
    @State private var isResolvingURL = false
    // v1.8.17 VOD version switching (Dispatcharr Direct Connect only):
    // the per-provider copies of this deduped movie/series from
    // /api/vod/{movies|series}/<id>/providers/. UI renders only when
    // more than one copy exists; nil selection = server priority +
    // failover (the pre-feature behavior, labeled "Auto").
    @State private var versionProviders: [DispatcharrVODProviderRelation] = []
    /// Measured stream properties per relation id, filled in progressively
    /// after the picker renders (each lookup can hit the upstream panel).
    @State private var versionMedia: [Int: DispatcharrVODProviderMedia] = [:]
    /// What THIS device measured while playing each copy, loaded once per
    /// screen entry and refreshed when a player closes. Fills the gaps the
    /// upstream panels leave (several publish a bitrate and nothing else).
    @State private var learnedVersionStreams: [Int: VODLearnedStream] = [:]
    @State private var selectedVersion: DispatcharrVODProviderRelation?
    @State private var versionPickerPresented = false
    /// Options handed to the player so its Options menu can switch
    /// versions mid-play; rebuilt at each launch for the item being played.
    @State private var playingVersionOptions: [VODVersionOption] = []
    /// Which copy the current playback was pinned to, passed to the player so
    /// it can attribute its measurements. Nil for Auto (the server chose, so
    /// there is no copy to credit).
    @State private var playingVersionOptionID: Int?
    @Binding var isPlaying: Bool

    private var server: ServerConnection? {
        servers.first { $0.id == item.serverID }
    }

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            ScrollView {
                // v1.6.12: explicit `.frame(maxWidth: .infinity, alignment: .leading)`
                // on this outer VStack clamps the column to the
                // ScrollView's content width. Without it, an
                // `.frame(maxWidth: .infinity)` on a deeper child
                // (e.g. metaRow's value Text) propagates up through
                // the leading-aligned VStack and bleeds the layout
                // past the safe-area's leading edge, which clipped
                // the first letter off every plot/genre/cast line
                // in the v1.6.12 enrichment work.
                VStack(alignment: .leading, spacing: 0) {
                    if usesTVMovieLayout {
                        #if os(tvOS)
                        tvMovieHero
                        if item.type == .series { confirmsSeasonClear(tvSeasonsSection) }
                        if item.type == .series { serverEpisodesRetry }
                        #endif
                    } else {
                        #if os(iOS)
                        phoneHeader
                        #endif
                        infoSection
                    }
                    castCrewSection
                    if usesTVMovieLayout {
                        #if os(tvOS)
                        tvDetailsBlock
                        tvRelatedSection
                        tvRelatedRefresh
                        #endif
                    }
                    if item.type == .series, !usesTVMovieLayout {
                        confirmsSeasonClear(episodeSection)
                        serverEpisodesRetry
                    }
                    #if os(iOS)
                    // Phone: the same TMDB-recommendations-in-library strip
                    // tvOS has, under the cast (movies) or the episodes
                    // (series). Logan 2026-09-09.
                    if !usesTVMovieLayout {
                        phoneRelatedSection
                        tvRelatedRefresh
                    }
                    #endif
                    if TMDBPosters.isEnabled {
                        TMDBAttributionView(style: .long)
                            .padding(.horizontal, usesTVMovieLayout ? 56 : 16)
                            .padding(.top, 24)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(tvOS)
                // The last row sat flush against the bottom of the screen, so
                // the cast cards' names and roles were clipped and a focused
                // card's scale had nowhere to grow into. Give the column a
                // bottom inset to scroll past.
                .padding(.bottom, 60)
                #else
                // iPhone/iPad: the tab bar is hidden on detail pages (Android
                // parity, 2026-10-03), so only a small margin above the
                // bottom safe area keeps the TMDB attribution clear of the
                // home indicator.
                .padding(.bottom, 16)
                #endif
                #if os(tvOS)
                // Scope focus so the movie Play button can be the default
                // target (see detailFocusNS). The top tab bar is owned by
                // OnDemandView now (hidden while a detail is pushed), so the
                // old scroll observer that drove its visibility is gone.
                .focusScope(detailFocusNS)
                #endif
            }
            // Movie layout: the hidden tab bar's inset is dead space; let
            // the hero take it (Logan 2026-09-04).
            .ignoresSafeArea(.container, edges: usesTVMovieLayout ? .top : [])
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbarBackground(Color.appBackground, for: .navigationBar)
        #if os(tvOS)
        // Hide the top tab bar while this detail is pushed. The Movies/Series
        // grid roots assert it back to .visible, so popping restores it. (The
        // earlier OnDemandView-level toggle hid it but did not re-assert on pop
        // on tvOS 27, leaving the bar gone after backing out.)
        .toolbar(.hidden, for: .tabBar)
        // When the async TMDB cast strip realises, its `.card` buttons steal
        // focus from Play. resetFocus + prefersDefaultFocus is NOT enough here
        // (tvOS drops a single focus write while the new row lays out), so
        // drive the Play @FocusState in a short retry loop until the engine
        // accepts it. Movie only; fires on the credits nil -> non-nil edge.
        .onChange(of: tmdbCredits == nil) { _, isNil in
            guard item.type == .movie || usesTVMovieLayout, !isNil else { return }
            Task { @MainActor in
                resetFocus(in: detailFocusNS)
                for _ in 0..<8 {
                    playFocused = true
                    try? await Task.sleep(nanoseconds: 70_000_000)
                    if playFocused { break }
                }
            }
        }
        // GH #63: on tvOS 26.5/27 the pushed detail renders with NO
        // in-page focus at all (the tab bar stays live above it, Up
        // reaches the pills, and every Select is a no-op because Play
        // never receives focus). The credits-edge driver above never
        // fires when TMDB credits are absent, so ALSO assert Play on
        // appear with the same retry loop the credits path needed.
        .onAppear {
            guard item.type == .movie || usesTVMovieLayout else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                resetFocus(in: detailFocusNS)
                for attempt in 0..<10 {
                    playFocused = true
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    if playFocused {
                        debugLog("[VOD-Play] onAppear focus driver landed (attempt \(attempt))")
                        break
                    }
                }
                if !playFocused {
                    debugLog("[VOD-Play] onAppear focus driver FAILED after 10 attempts")
                }
            }
        }
        #endif
        // The AVPlayer container plays over this page without a cover, so
        // the cover's onDisappear below never runs for it: follow the stored
        // choice live instead (fallback or in-player switch, 2026-11-17).
        .onReceive(NotificationCenter.default.publisher(for: VODVersionSelectionStore.didChange)) { note in
            guard (note.userInfo?["key"] as? String) == versionSelectionKey else { return }
            restoreRememberedVersion()
        }
        .task {
            await loadDetail()
            noteMediaServerOpened()
            await autoPlayIfAsked()
            await loadVersionProviders()
            // Provider-info has settled once loadDetail() returns (the
            // task is sequential), satisfying the backfill's settled gate.
            await loadTMDBDetailsIfNeeded()
            await loadTMDBCreditsIfNeeded()
            await loadTMDBPosterIfNeeded()
            // The phone's hero has a backdrop now too (Android parity, 2026-12-18).
            await loadTMDBBackdropIfNeeded()
            await loadRelatedIfNeeded()
        }
        .task(id: titleSourcesKey) {
            await loadTitleSources()
        }
        .onAppear { watchlisted = WatchlistManager.contains(item) }
        .onChange(of: seasonSeatKey) { _, _ in seatSelectedSeason() }
        // Plex's library can finish loading after the page opened; link the title then.
        .onChange(of: mediaServer.libraryLoaded) { _, loaded in
            if loaded { noteMediaServerOpened() }
        }
        .confirmationDialog("Version", isPresented: $versionPickerPresented, titleVisibility: .visible) {
            // A leading checkmark marks the active choice.
            Button(selectedVersion == nil ? "✓ Auto (recommended)" : "Auto (recommended)") {
                rememberVersion(nil)
            }
            ForEach(versionProviders) { rel in
                Button(selectedVersion?.id == rel.id ? "✓ \(label(for: rel))" : label(for: rel)) {
                    rememberVersion(rel)
                }
            }
        }
        .sheet(item: $requestPage) { title in NavigationStack { SeerrTitleView(title: title) } }
        // What was watched moves the next episode and the progress: read again once the server has it.
        .fullScreenCover(item: $plexPlaying, onDismiss: {
            guard let serverKey else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                await loadServerTitle(serverKey)
            }
        }) { PlexPlayerView(target: $0) }
        #if os(tvOS)
        .fullScreenCover(item: $bioPerson) { person in
            PersonBioSheet(person: person, resolve: resolveKnownFor)
        }
        #else
        .sheet(item: $bioPerson) { person in
            PersonBioSheet(person: person, resolve: resolveKnownFor)
        }
        #endif
        .navigationDestination(item: $knownForPush) { pushed in
            VODDetailView(item: pushed, isPlaying: $isPlaying)
        }
        #if os(iOS)
        // Android parity (2026-10-03): no bottom tab bar on VOD detail pages.
        // Counted push/pop so a detail pushed from a detail stays bar-less.
        // The alpha and mask hide left the bar's layout height reserved, an
        // empty strip under the TMDB footer (Logan 2026-10-04). Hiding it
        // through the toolbar API drops that bottom inset while pushed; the
        // mask and collapse state above still own the pop restore.
        .toolbar(.hidden, for: .tabBar)
        // iPhone Duo vertical bar: the Control-a-TV item on the detail too
        // (Logan 2026-11-09).
        .aerioVerticalBarControlATV()
        .onAppear { TabBarCollapseState.shared.enterDetail() }
        .onDisappear { TabBarCollapseState.shared.leaveDetail() }
        #endif
        .fullScreenCover(item: $playingURL) { wrapper in
            PlayerView(
                urls: [wrapper.url],
                title: playingTitle,
                headers: playingHeaders,
                isLive: false,
                artworkURL: (playingPosterURL.flatMap { URL(string: $0) }) ?? item.posterURL,
                vodID: playingVodID,
                vodPosterURL: playingPosterURL ?? item.posterURL?.absoluteString,
                vodServerID: item.serverID.uuidString,
                vodType: playingVodType,
                vodVersionOptions: playingVersionOptions,
                vodSelectedVersionID: playingVersionOptionID,
                vodVersionSelectionKey: versionSelectionKey
            )
            .onDisappear {
                isPlaying = false
                // Pick up whatever that playback session measured, so a copy
                // the upstream panel never described now reads with its real
                // resolution and codecs.
                refreshLearnedVersionStreams()
                // An in-player Switch Version persists its own choice; adopt
                // it so the detail pill agrees with what actually played.
                restoreRememberedVersion()
                #if os(tvOS)
                // Restore the root safe area the full-screen cover can
                // collapse on tvOS, otherwise the tab bar leaks off the
                // top of the screen until the app is relaunched.
                DispatchQueue.main.async { aerioRestoreRootSafeAreaInsets() }
                #endif
            }
        }
    }

    // MARK: - tvOS movie layout (Movies tab redesign, 2026-09-04)
    //
    // Full-bleed backdrop hero in the Movies tab style: art clipped to the
    // rounded shape, opaque leading band and bottom fade into the page,
    // title / meta / plot / action row drawn over it. Trailer and TMDB are
    // buttons that open a QR overlay instead of two static QR blocks.
    // Movies only for now; series get their own pass with the TV Shows tab.

    /// tvOS movie and series detail use the redesigned layout (episodes
    /// have no page of their own).
    private var usesTVMovieLayout: Bool {
        #if os(tvOS)
        return item.type == .movie || item.type == .series
        #else
        return false
        #endif
    }

    #if os(tvOS)
    /// Trailer / TMDB link shown as a scannable QR overlay.
    private struct QRLink: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let url: URL
    }
    @State private var qrLink: QRLink?
    #endif
    /// "Related" strip: TMDB recommendations narrowed to the library
    /// (tvOS and iPhone).
    @State private var relatedItems: [VODDisplayItem] = []
    /// The TMDB candidates, kept so the library match can re-run when the
    /// sweep publishes more titles (a page opened 20 s after launch matched
    /// against a near-empty library: 40 candidates -> 0, Logan 2026-09-04).
    @State private var relatedCandidates: [TMDBKnownForItem] = []
    /// Series page: TMDB id once known.
    @State private var seriesTMDBID: String?
    @State private var relatedMatchedCount = -1
    @ObservedObject private var relatedLibrary = VODStore.shared

    /// TMDB backdrop first when a key is set, then the provider's, then a
    /// poster (Logan 2026-09-04: TMDB is the priority, provider the fallback).
    @State private var tmdbBackdropURL: URL?
    private var tvHeroURL: URL? {
        detailBackdropURL ?? detailPosterURL
    }

    @MainActor
    private func loadTMDBBackdropIfNeeded() async {
        guard item.type == .movie || item.type == .series, tmdbBackdropURL == nil,
              TMDBArtCache.shared.backdropURL(for: item) == nil,
              TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        tmdbBackdropURL = await TMDBService.backdropURL(for: item, apiKey: apiKey)
    }

    // TMDB first once a match exists (Logan 2026-11-03: "It should be
    // pulling from TMDB"): the matched details record, then the art cache
    // row the grid and hero use, then the server. With TMDB off both TMDB
    // sources are nil, so the server values show everywhere.
    private var art: TMDBArtCache { TMDBArtCache.shared }
    private var mergedYear: String {
        if let y = tmdbDetails?.year, !y.isEmpty { return y }
        if let y = art.year(for: item) { return y }
        let detailYear = (fullMovie?.releaseYear ?? fullSeries?.releaseYear) ?? ""
        return detailYear.isEmpty ? item.releaseYear : detailYear
    }
    private var mergedRating: String {
        if let r = tmdbDetails?.voteAverage, !r.isEmpty { return r }
        if let r = art.rating(for: item) { return r }
        let infoRating = (fullMovie?.rating ?? fullSeries?.rating) ?? ""
        let raw = (infoRating.isEmpty ? item.rating : infoRating).trimmingCharacters(in: .whitespaces)
        return (raw == "0" || raw == "0.0") ? "" : raw
    }
    private var mergedRuntime: String {
        if let m = tmdbDetails?.runtimeMinutes, m > 0, item.type == .movie {
            return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
        }
        return fullMovie?.duration ?? ""
    }
    /// Poster: the matched TMDB record, the art cache, then the playlist.
    private var detailPosterURL: URL? {
        tmdbDetails?.posterPath.flatMap { TMDBService.imageURL(path: $0, size: "w500") }
            ?? (TMDBPosters.isEnabled ? art.posterURL(for: item) : nil)
            ?? item.posterURL ?? tmdbPosterURL
    }
    /// Backdrop: the matched TMDB record, the art cache, then the server.
    private var detailBackdropURL: URL? {
        tmdbDetails?.backdropPath.flatMap { TMDBService.imageURL(path: $0, size: "w1280") }
            ?? (TMDBPosters.isEnabled ? art.backdropURL(for: item) : nil)
            ?? tmdbBackdropURL
            ?? (fullMovie?.backdropURL ?? fullSeries?.backdropURL)
    }
    // TMDB first when it answered, provider otherwise (Logan 2026-09-04).
    private func tmdbFirst(_ tmdb: String?, _ server: String) -> String {
        if let t = tmdb, !t.isEmpty { return t }
        return server
    }
    private var mergedPlot: String {
        tmdbFirst(tmdbDetails?.overview ?? TMDBArtCache.shared.overview(for: item),
                  fullMovie?.plot ?? fullSeries?.plot ?? "")
    }
    private var mergedGenre: String {
        tmdbFirst(tmdbDetails?.genres ?? art.genres(for: item), fullMovie?.genre ?? fullSeries?.genre ?? "")
    }
    private var mergedCast: String {
        tmdbFirst(tmdbDetails?.castTop, fullMovie?.cast ?? fullSeries?.cast ?? "")
    }
    private var mergedDirector: String {
        tmdbFirst(tmdbDetails?.director, fullMovie?.director ?? fullSeries?.director ?? "")
    }
    /// Per-season TMDB episode info (stills on every platform; on tvOS also
    /// the episode names and the "In this episode" people strip).
    @State private var seasonInfo: [Int: [Int: TMDBService.EpisodeInfo]] = [:]

    private func loadSeasonInfoIfNeeded() async {
        guard let tv = seriesTMDBID, let series = fullSeries, selectedSeason < series.seasons.count,
              TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        let n = series.seasons[selectedSeason].seasonNumber
        guard seasonInfo[n] == nil else { return }
        let eps = await TMDBService.seasonEpisodes(tvID: tv, season: n, apiKey: apiKey)
        seasonInfo[n] = Dictionary(uniqueKeysWithValues: eps.map { ($0.episodeNumber, $0) })
    }

    private func info(for ep: VODEpisode) -> TMDBService.EpisodeInfo? {
        seasonInfo[ep.seasonNumber]?[ep.episodeNumber]
    }

    /// Card title: the provider's own episode title when it says more than
    /// the show's name, else TMDB's, else "Episode N".
    private func episodeTitle(_ ep: VODEpisode) -> String {
        let own = ep.cleanedTitle(showName: item.name)
        if own.count > 2 { return own }
        return info(for: ep)?.name ?? "Episode \(ep.episodeNumber)"
    }

    /// Episode thumbnail: TMDB still first (Logan 2026-09-04), provider
    /// thumbnail as fallback. Android SeriesDetailScreen.episodeStill.
    private func episodeStillURL(_ ep: VODEpisode) -> URL? {
        info(for: ep)?.stillPath.flatMap { TMDBService.profileImageURL(path: $0, size: "w780") } ?? ep.posterURL
    }

    #if os(tvOS)
    /// The episode card that holds focus (drives "In this episode").
    @FocusState private var focusedEpisodeID: String?
    /// The season pill that holds focus.
    @FocusState private var focusedSeason: Int?
    /// Focus was last above the episode strip, so the strip is about to be entered from there.
    @State private var aboveStrip = true
    /// Last episode card that held focus. The people strip keys off this,
    /// not the live focus: keyed off focus it unmounted the instant focus
    /// left the card, so Down from a card had nowhere to land (Logan
    /// 2026-09-04: could not reach Cast & Crew).
    @State private var peopleEpisodeID: String?
    private var tvMovieHero: some View {
        TVDetailHero(art: DetailArt(url: tvHeroURL, headers: serverHeaders(for: tvHeroURL), fromPlaylist: true),
                     title: item.displayName, meta: detailMeta, rating: detailRating, plot: mergedPlot,
                     badges: detailBadges) {
            // Play, Watchlist and Get on Plex in the row; the rest in More, so none is clipped.
            TVDetailButtons(plays: detailPlays, status: detailStatus, actions: detailActions,
                            menuTitle: item.displayName, firstFocus: $playFocused, focusScope: detailFocusNS)
        }
        .sheet(item: $qrLink) { link in
            TVQRLinkSheet(link: TVQRLink(title: link.title, url: link.url.absoluteString), subtitle: link.subtitle)
        }
    }

    /// Guest stars and key crew for the focused episode.
    @ViewBuilder
    private var tvEpisodePeopleStrip: some View {
        if let series = fullSeries, selectedSeason < series.seasons.count,
           let id = peopleEpisodeID,
           let ep = series.seasons[selectedSeason].episodes.first(where: { $0.id == id }),
           let info = info(for: ep) {
            let people = info.crew + info.guestStars
            if !people.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("In Episode \(ep.episodeNumber)")
                        .scaledFont(.headlineSmall)
                        .foregroundColor(.textPrimary)
                        .padding(.horizontal, 56)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(people) { person in
                                PersonCard(person: person) { bioPerson = person }
                            }
                        }
                        .padding(.horizontal, 56)
                        .padding(.vertical, 36)
                    }
                }
                .focusSection()
            }
        }
    }

    /// Season pills and the selected season's episodes as 16:9 cards.
    @ViewBuilder
    private var tvSeasonsSection: some View {
        if isLoadingDetail, fullSeries?.seasons.isEmpty ?? true {
            HStack(spacing: 10) {
                ProgressView().tint(.accentPrimary)
                Text("Loading episodes…").scaledFont(.labelMedium.subtext()).foregroundColor(Color.contrastText(.textTertiary))
            }
            .padding(.horizontal, 56)
            .padding(.top, 8)
        } else if let series = fullSeries, !series.seasons.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                if series.seasons.count > 1 {
                    let marks = progressByEpisodeID
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Array(series.seasons.enumerated()), id: \.offset) { idx, season in
                                Button { selectedSeason = idx; seasonPicked = true } label: {
                                    Text("Season \(season.seasonNumber)")
                                        .scaledFont(.system(size: 22, weight: .medium))
                                }
                                .buttonStyle(MoviesPillStyle(isSelected: selectedSeason == idx))
                                .focused($focusedSeason, equals: idx)
                                .contextMenu { seasonMenu(idx, season, marks: marks) }
                            }
                        }
                        .padding(.horizontal, 56)
                        .padding(.vertical, 12)
                    }
                    .focusSection()
                    // Up or Down into the row lands on the season being shown.
                    .defaultFocus($focusedSeason, selectedSeason, priority: .userInitiated)
                } else {
                    Text("Episodes")
                        .scaledFont(.headlineSmall)
                        .foregroundColor(.textPrimary)
                        .padding(.horizontal, 56)
                }
                if selectedSeason < series.seasons.count {
                    let episodes = series.seasons[selectedSeason].episodes
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 32) {
                            ForEach(episodes) { ep in
                                TVEpisodeCard(episode: ep, title: episodeTitle(ep),
                                              stillURL: episodeStillURL(ep),
                                              headers: serverHeaders(for: episodeStillURL(ep)),
                                              progress: progressByEpisodeID[ep.id]) {
                                    playEpisode(ep)
                                }
                                .focused($focusedEpisodeID, equals: ep.id)
                                .contextMenu {
                                    episodeMenu(ep, watched: progressByEpisodeID[ep.id]?.isFinished == true)
                                }
                            }
                        }
                        .padding(.horizontal, 56)
                        .padding(.vertical, 36)
                    }
                    .focusSection()
                    // Down into the strip lands on the episode to watch next; Up from the cast
                    // returns to the card that was left.
                    .defaultFocus($focusedEpisodeID, stripEntryID(episodes), priority: .userInitiated)
                }
            }
            .padding(.top, 4)
            .onChange(of: focusedEpisodeID) { _, id in
                if let id { peopleEpisodeID = id; aboveStrip = false }
            }
            .onChange(of: focusedSeason) { _, season in if season != nil { aboveStrip = true } }
            .onChange(of: playFocused) { _, focused in if focused { aboveStrip = true } }
            .onChange(of: selectedSeason) { _, _ in peopleEpisodeID = nil }
            .task(id: "\(seriesTMDBID ?? "")|\(selectedSeason)|\(fullSeries?.seasons.count ?? 0)") {
                await loadSeasonInfoIfNeeded()
            }
        }
    }

    private func stripEntryID(_ episodes: [VODEpisode]) -> String? {
        if !aboveStrip, let left = peopleEpisodeID, episodes.contains(where: { $0.id == left }) { return left }
        return StripEntry.id(in: episodes.map(\.id), marks: progressByEpisodeID) ?? episodes.first?.id
    }
    #endif

    /// Long press on an episode card. Watched writes a finished row (kept
    /// so Continue Watching can advance past it); Unwatched deletes it.
    private func toggleWatched(_ ep: VODEpisode, watched: Bool) {
        if serverKey != nil {
            markOnServer([ep.id], watched: watched)
        } else if watched {
            WatchProgressManager.save(
                vodID: ep.id, title: episodeLaunchTitle(ep), positionMs: 0, durationMs: 0,
                posterURL: ep.posterURL?.absoluteString, vodType: "episode", isFinished: true,
                streamURL: ep.streamURL?.absoluteString, serverID: ep.serverID.uuidString,
                seriesID: ep.seriesID, seasonNumber: ep.seasonNumber, episodeNumber: ep.episodeNumber)
        } else {
            WatchProgressManager.delete(vodID: ep.id, serverID: ep.serverID.uuidString)
            MediaPlaylistWatch.shared.marked(vodID: ep.id, watched: false)
        }
    }

    /// "Mark as Watched / Unwatched" for one episode, and for its season when the show has no
    /// season buttons to long press.
    @ViewBuilder
    private func episodeMenu(_ ep: VODEpisode, watched: Bool) -> some View {
        Button {
            toggleWatched(ep, watched: !watched)
        } label: {
            Label(watched ? "Mark as Unwatched" : "Mark as Watched",
                  systemImage: watched ? "eye.slash" : "checkmark.circle")
        }
        if let seasons = fullSeries?.seasons, seasons.count == 1 {
            seasonMenu(0, seasons[0], marks: progressByEpisodeID)
        }
    }

    /// Long press on a season. Unwatched asks first, since the resume points go too.
    private func seasonMenu(_ index: Int, _ season: VODSeason, marks: [String: WatchMark]) -> some View {
        let watched = SeasonMarking.allWatched(season.episodes.map(\.id), marks: marks)
        return Button {
            // The page stays on the season being marked.
            selectedSeason = index
            seasonPicked = true
            if watched { seasonToClear = season } else { markSeason(season, watched: true) }
        } label: {
            Label(SeasonMarking.label(season: season.seasonNumber, allWatched: watched),
                  systemImage: watched ? "eye.slash" : "checkmark.circle")
        }
    }

    private func markSeason(_ season: VODSeason, watched: Bool) {
        if serverKey != nil {
            markOnServer(season.episodes.map(\.id), watched: watched)
            return
        }
        let episodes = season.episodes.sorted { $0.episodeNumber < $1.episodeNumber }.map { ep in
            WatchProgressManager.SeasonEpisode(
                vodID: ep.id, title: episodeLaunchTitle(ep), posterURL: ep.posterURL?.absoluteString,
                streamURL: ep.streamURL?.absoluteString, serverID: ep.serverID.uuidString,
                seriesID: ep.seriesID, seasonNumber: ep.seasonNumber, episodeNumber: ep.episodeNumber)
        }
        WatchProgressManager.markSeason(episodes, watched: watched)
    }

    /// A server-only show's episodes marked: on its server only (and every other server that has
    /// them), never in this device's progress or sync. The page shows the mark at once.
    private func markOnServer(_ ids: [String], watched: Bool) {
        let now = Int64(Date().timeIntervalSince1970)
        let episodes = ids.compactMap { serverEpisodes[$0] }
        for ep in episodes { serverEpisodes[ep.ratingKey] = ServerShowSource.marked(ep, watched: watched, nowSec: now) }
        let titles = episodes.map { WatchedTitle($0) }
        guard !titles.isEmpty else { return }
        Task {
            if titles.count == 1 {
                await mediaServer.markWatched(titles[0], watched: watched)
            } else {
                await mediaServer.markWatched(titles, watched: watched)
            }
        }
    }

    /// Asked before a season's marks and resume points go.
    private func confirmsSeasonClear(_ content: some View) -> some View {
        content.alert("Clear all Season \(seasonToClear?.seasonNumber ?? 0) progress?",
                      isPresented: Binding(get: { seasonToClear != nil }, set: { if !$0 { seasonToClear = nil } }),
                      presenting: seasonToClear) { season in
            Button("Cancel", role: .cancel) {}
            Button("Mark as Unwatched", role: .destructive) { markSeason(season, watched: false) }
        } message: { _ in
            Text("Every episode will be marked as unwatched, and resume points are removed.")
        }
    }

    /// Related titles (TMDB recommendations, library only). Matching runs
    /// off the main thread over a snapshot: the first version walked all
    /// ~5k titles per suggestion on the main actor and froze the page
    /// (Logan 2026-09-04 16:11).
    @MainActor
    private func loadRelatedIfNeeded() async {
        guard relatedCandidates.isEmpty,
              TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        let isMovie = item.type == .movie
        let stored = [fullMovie?.tmdbID, fullSeries?.tmdbID, item.movie?.tmdbID, item.series?.tmdbID]
            .compactMap { $0 }.first { !$0.isEmpty }
        let tmdbID: String?
        if let stored { tmdbID = stored } else {
            tmdbID = await TMDBService.resolveID(forTitle: item.displayName, isMovie: isMovie, apiKey: apiKey)
        }
        guard let tmdbID else { return }
        if !isMovie { seriesTMDBID = tmdbID }
        relatedCandidates = await TMDBService.recommendations(forTMDBID: tmdbID, isMovie: isMovie, apiKey: apiKey)
        await matchRelatedAgainstLibrary()
    }

    /// Re-runs the library match; cheap enough to repeat as the sweep
    /// publishes (a dictionary build over a snapshot, off the main thread).
    @MainActor
    private func matchRelatedAgainstLibrary() async {
        let recs = relatedCandidates
        guard !recs.isEmpty else { return }
        // Two indexed catalog reads (strict tmdb id, then normalized title
        // for rows that carry no id) plus the resident server-search rows.
        // The old path built a dictionary over the WHOLE library, which a
        // paged catalog neither can nor should do.
        let kind: VODItemType = item.type == .movie ? .movie : .series
        let searchRows = item.type == .movie
            ? VODStore.shared.movieSearchResults
            : VODStore.shared.seriesSearchResults
        let stamp = VODStore.shared.catalogRevision &+ searchRows.count
        guard stamp != relatedMatchedCount else { return }
        relatedMatchedCount = stamp
        let selfID = item.id
        let byTMDB = await VODStore.shared.itemsByTMDBID(kind: kind, tmdbIDs: recs.map(\.id))
        let byTitle = await VODStore.shared.itemsByNormalizedTitle(
            kind: kind, titles: recs.map { VODCatalogStore.normalized($0.title) }, requireNoTMDBID: true)
        let searchMatcher = LibraryMatcher(searchRows)
        var seen: Set<String> = [selfID]
        var hits: [VODDisplayItem] = []
        for rec in recs {
            let hit = byTMDB[rec.id]
                ?? byTitle[VODCatalogStore.normalized(rec.title)]
                ?? searchMatcher.match(tmdbID: rec.id, title: rec.title)
            guard let hit, seen.insert(hit.id).inserted else { continue }
            hits.append(hit)
            if hits.count >= 12 { break }
        }
        debugLog("🎬 Related: \(recs.count) TMDB recommendations -> \(hits.count) in the catalog")
        // Hidden titles stay out of Related too.
        relatedItems = HiddenVODStore.shared.visible(hits)
    }

    #if os(tvOS)
    @ViewBuilder
    private var tvRelatedSection: some View {
        if !relatedItems.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Available Related Titles")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, 56)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 32) {
                        ForEach(relatedItems) { related in
                            Button { pushDetail(related) } label: {
                                VODPosterCard(item: related, headers: playlistHeaders(of: related), badge: MediaServerManager.shared.posterBadge(related))
                                    .frame(width: 200)
                            }
                            .buttonStyle(MoviesPosterFocusStyle())
                            .contextMenu {
                                Button {
                                    WatchlistManager.toggle(related)
                                } label: {
                                    Label(WatchlistManager.contains(related) ? "Remove from Watchlist" : "Add to Watchlist",
                                          systemImage: WatchlistManager.contains(related) ? "bookmark.slash" : "bookmark")
                                }
                                HiddenVODStore.menuButton(related)
                            }
                        }
                    }
                    .padding(.horizontal, 56)
                    .padding(.vertical, 36)
                }
            }
            .padding(.top, 16)
            .focusSection()
        }
    }

    #endif
    #if os(iOS)
    /// Phone strip: 110pt posters, 12pt apart, same insets as the cast row.
    @ViewBuilder
    private var phoneRelatedSection: some View {
        if !relatedItems.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Related")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(relatedItems) { related in
                            Button { pushDetail(related) } label: {
                                VODPosterCard(item: related, headers: playlistHeaders(of: related), badge: MediaServerManager.shared.posterBadge(related))
                                    .frame(width: 110)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    WatchlistManager.toggle(related)
                                } label: {
                                    Label(WatchlistManager.contains(related) ? "Remove from Watchlist" : "Add to Watchlist",
                                          systemImage: WatchlistManager.contains(related) ? "bookmark.slash" : "bookmark")
                                }
                                HiddenVODStore.menuButton(related)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .padding(.top, 8)
        }
    }
    #endif

    /// Re-match once the sweep has published more titles.
    private var tvRelatedRefresh: some View {
        Color.clear.frame(height: 0)
            .onChange(of: relatedLibrary.catalogRevision) { _, _ in
                Task { await matchRelatedAgainstLibrary() }
            }
    }

    #if os(tvOS)
    /// Two-column facts block under the cast strip.
    private var tvFacts: [(String, String)] {
        var facts: [(String, String)] = []
        let genre = mergedGenre
        if !genre.isEmpty { facts.append(("Genre", genre)) }
        let released = fullMovie?.releaseDate ?? fullSeries?.releaseDate ?? ""
        if released.count > 4 { facts.append(("Released", released)) }
        if !mergedRuntime.isEmpty { facts.append(("Runtime", mergedRuntime)) }
        if let series = fullSeries, !series.seasons.isEmpty {
            let eps = series.seasons.reduce(0) { $0 + $1.episodes.count }
            let sN = series.seasons.count
            facts.append(("Seasons", "\(sN) season\(sN == 1 ? "" : "s"), \(eps) episode\(eps == 1 ? "" : "s")"))
        }
        let director = mergedDirector
        if !director.isEmpty { facts.append(("Director", director)) }
        if castCrewPeople.isEmpty {
            let cast = mergedCast
            if !cast.isEmpty { facts.append(("Cast", cast)) }
        }
        let country = fullMovie?.country ?? fullSeries?.country ?? ""
        if !country.isEmpty { facts.append(("Country", country)) }
        let langs = item.languageTags
        if !langs.isEmpty { facts.append(("Languages", langs.joined(separator: ", "))) }
        return facts
    }

    @ViewBuilder
    private var tvDetailsBlock: some View {
        let facts = tvFacts
        if !facts.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text("Details")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading),
                                    GridItem(.flexible(), alignment: .topLeading)],
                          alignment: .leading, spacing: 18) {
                    ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(fact.0.uppercased())
                                .scaledFont(.system(size: 16, weight: .semibold))
                                .foregroundColor(Color.contrastText(.textTertiary))
                                .tracking(1)
                            Text(fact.1)
                                .scaledFont(.bodyMedium.subtext())
                                .foregroundColor(Color.contrastText(.textSecondary))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.trailing, 40)
                    }
                }
                tmdbSourceNote
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 56)
            .padding(.top, 8)
        } else {
            tmdbSourceNote
                .padding(.horizontal, 56)
        }
    }
    #endif

    // MARK: - Info
    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // When a show being watched has its next episode (Android
            // NextEpisodeNote, phone only).
            if item.type == .series, let line = titleSources.nextEpisodeLine {
                Text(line)
                    .scaledFont(.bodySmall.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
            }
            // The synopsis: TMDB's when there is one, as the TV hero shows.
            let plot = mergedPlot
            if !plot.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(plot)
                        .scaledFont(.bodyMedium.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                        .lineLimit(plotExpanded ? nil : 4)
                        .fixedSize(horizontal: false, vertical: true)
                    // A long plot stays reachable (Android ExpandablePlot).
                    if plot.count > 220 {
                        Button(plotExpanded ? "Less" : "More") { plotExpanded.toggle() }
                            .scaledFont(.labelMedium.weight(.semibold))
                            .foregroundColor(.accentPrimary)
                            .buttonStyle(.plain)
                    }
                }
            }

            // Version, Trailer and View on TMDB are round actions in the
            // header now (Android parity, 2026-12-18).

            let serverGenre = fullMovie?.genre ?? fullSeries?.genre ?? ""
            let genre = serverGenre.isEmpty ? (tmdbDetails?.genres ?? "") : serverGenre
            if !genre.isEmpty {
                metaRow(label: "Genre", value: genre)
            }
            // v0.26.0 reliably populates release_date from basic sync.
            // The hero already shows the year, so only surface the full
            // date here when it carries more than the year (e.g. a
            // month/day). Pure-year values are skipped as redundant.
            let released = fullMovie?.releaseDate ?? fullSeries?.releaseDate ?? ""
            if released.count > 4 {
                metaRow(label: "Released", value: released)
            }
            // The classic Cast/Director text rows are suppressed while the
            // Cast & Crew photo strip renders (it carries the same names
            // with headshots); they remain as the fallback when TMDB
            // enrichment is off or returned nothing.
            if castCrewPeople.isEmpty {
                let serverCast = fullMovie?.cast ?? fullSeries?.cast ?? ""
                let cast = serverCast.isEmpty ? (tmdbDetails?.castTop ?? "") : serverCast
                if !cast.isEmpty {
                    metaRow(label: "Cast", value: cast)
                }
                let serverDirector = fullMovie?.director ?? fullSeries?.director ?? ""
                let director = serverDirector.isEmpty ? (tmdbDetails?.director ?? "") : serverDirector
                if !director.isEmpty {
                    metaRow(label: "Director", value: director)
                }
            }
            let country = fullMovie?.country ?? fullSeries?.country ?? ""
            if !country.isEmpty {
                metaRow(label: "Country", value: country)
            }

            tmdbSourceNote
        }
        // v1.6.12 (third pass): clamp infoSection to fill width
        // BEFORE padding so the .padding(.horizontal, 16) carves
        // 16pt margins out of the screen-wide column. Earlier
        // iterations applied `.padding(16)` to a VStack that was
        // sizing to its natural content width, the padding was
        // applied but produced an outer frame narrower than the
        // screen, then the parent leading-aligned VStack pinned
        // that narrow frame to x=0 of the screen, putting the
        // content at x=padding (which looks correct in isolation
        // but visually presents as a narrower column hugging the
        // left edge with no breathing room from the safe area).
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    // MARK: - TMDB source note
    //
    // Surfaces the opt-in TMDB poster fallback to the user (and doubles
    // as a verification aid): confirms when the artwork came from TMDB,
    // and turns an art-less item into a CTA to add a key. Shared by iOS
    // and tvOS, so it shows on both. Only the poster is sourced from
    // TMDB today; provider-supplied metadata is unchanged.
    @ViewBuilder
    private var tmdbSourceNote: some View {
        if tmdbPosterURL != nil && tmdbDetails != nil {
            tmdbNoteRow(
                icon: "checkmark.seal.fill",
                tint: .accentPrimary,
                text: "Poster and missing details pulled from TMDB using your API key."
            )
        } else if tmdbPosterURL != nil {
            // The poster shown above was supplied by TMDB.
            tmdbNoteRow(
                icon: "checkmark.seal.fill",
                tint: .accentPrimary,
                text: "Poster pulled from TMDB using your API key."
            )
        } else if tmdbDetails != nil {
            // Server artwork is present but TMDB filled in blank text
            // fields (plot/genre/cast/director/year/rating).
            tmdbNoteRow(
                icon: "checkmark.seal.fill",
                tint: .accentPrimary,
                text: "Missing details filled in from TMDB using your API key."
            )
        } else if item.posterURL == nil {
            if !TMDBPosters.isEnabled || TMDBPosters.apiKey == nil {
                // No provider artwork and no TMDB key supplied yet.
                tmdbNoteRow(
                    icon: "sparkles",
                    tint: .accentPrimary,
                    text: "No artwork from your provider. Enter a TMDB API key in Settings > Movies & TV Shows to fill it in automatically. Only works when TMDB has a matching title."
                )
            } else if tmdbLookupDone {
                // Key supplied and TMDB was queried, but nothing matched.
                tmdbNoteRow(
                    icon: "magnifyingglass",
                    tint: .textTertiary,
                    text: "No matching title found on TMDB."
                )
            }
        }
    }

    @ViewBuilder
    private func tmdbNoteRow(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .scaledFont(.labelSmall)
                .foregroundColor(tint)
            Text(text)
                .scaledFont(.labelSmall.subtext())
                .foregroundColor(Color.contrastText(.textTertiary))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
    }

    // MARK: - External links (Trailer + TMDB)

    /// Horizontal row of pill-shaped links opening the YouTube
    /// trailer and the TMDB movie/TV page in Safari. Hidden when
    /// neither identifier is present so the row doesn't stake out
    /// vertical space for two empty columns. iOS-only, see
    /// `infoSection` for the platform gate rationale.
    ///
    /// v1.6.12: now reads from `fullSeries` as a fallback so series
    /// detail pages get the same treatment as movies. The TMDB URL
    /// branches on `item.type` because TMDB uses `/movie/<id>` for
    /// films and `/tv/<id>` for shows, same `tmdb_id` namespace,
    /// different web path.

    /// Compose the TMDB page URL for a VOD item. `tmdbID` is the
    /// bare numeric ID Dispatcharr stores. TMDB uses different web
    /// paths for films vs. shows (`themoviedb.org/movie/<id>` and
    /// `themoviedb.org/tv/<id>`) even though both share a single
    /// numeric namespace, so we branch on `VODItemType`. Episodes
    /// fall back to the show's path; there's no per-episode TMDB
    /// page, and currently the episode rows aren't surfacing the
    /// link anyway. Cross-platform: iOS uses it for the Link pill,
    /// tvOS for the View on TMDB QR.
    private func tmdbURL(from id: String, type: VODItemType) -> URL? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pathSegment: String = {
            switch type {
            case .movie:           return "movie"
            case .series, .episode: return "tv"
            }
        }()
        return URL(string: "https://www.themoviedb.org/\(pathSegment)/\(trimmed)")
    }

    /// Build a YouTube watch URL from whatever shape Dispatcharr stores
    /// `youtube_trailer` in. Most providers send just the 11-char video
    /// key (`dQw4w9WgXcQ`), but a stray full URL or `youtu.be/<key>`
    /// shows up occasionally, handle both rather than producing a
    /// malformed URL. Cross-platform: tvOS uses it for the QR code.
    private func trailerURL(from raw: String) -> URL? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        if key.hasPrefix("http://") || key.hasPrefix("https://") {
            return URL(string: key)
        }
        if key.hasPrefix("youtu.be/") {
            return URL(string: "https://" + key)
        }
        return URL(string: "https://www.youtube.com/watch?v=\(key)")
    }

    #if os(tvOS)
    // MARK: - tvOS trailer QR


    /// Render a string as a QR-code image via CoreImage, scaled up with
    /// a nearest-neighbor transform so the modules stay crisp. Returns
    /// nil if generation fails. fileprivate so PersonBioSheet's person QR
    /// reuses the same generator.
    fileprivate static func qrCodeImage(from string: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        // Error correction H (parity spec): a phone camera reads a TV
        // screen at an angle through living-room lighting.
        filter.setValue("H", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
    #endif

    // MARK: - Episodes
    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isLoadingDetail {
                HStack { Spacer(); ProgressView().tint(.accentPrimary); Spacer() }
                    .padding(32)
            } else if let series = fullSeries, !series.seasons.isEmpty {
                // Season picker
                if series.seasons.count > 1 {
                    let marks = progressByEpisodeID
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(series.seasons.enumerated()), id: \.offset) { idx, season in
                                Button {
                                    withAnimation(.spring(response: 0.25)) { selectedSeason = idx }
                                    seasonPicked = true
                                } label: {
                                    Text("Season \(season.seasonNumber)")
                                        .scaledFont(.labelMedium)
                                        .foregroundColor(selectedSeason == idx ? .appBackground : Color.contrastText(.textSecondary))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(
                                            selectedSeason == idx
                                                ? AnyView(Capsule().fill(Color.accentPrimary))
                                                : AnyView(Capsule().fill(Color.elevatedBackground))
                                        )
                                }
                                #if os(tvOS)
                                .buttonStyle(TVNoHighlightButtonStyle())
                                #else
                                .buttonStyle(.plain)
                                #endif
                                .contextMenu { seasonMenu(idx, season, marks: marks) }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                // Episode list
                if selectedSeason < series.seasons.count {
                    let episodes = series.seasons[selectedSeason].episodes
                    ForEach(episodes) { ep in
                        episodeRow(ep)
                            .contextMenu { episodeMenu(ep, watched: progressByEpisodeID[ep.id]?.isFinished == true) }
                    }
                }
            }
        }
        .padding(.bottom, 32)
        // Same per-season TMDB fetch the tvOS cards use, so the rows can show
        // TMDB episode stills (GH #121; Android parity).
        .task(id: "\(seriesTMDBID ?? "")|\(selectedSeason)|\(fullSeries?.seasons.count ?? 0)") {
            await loadSeasonInfoIfNeeded()
        }
    }

    private func episodeRow(_ ep: VODEpisode) -> some View {
        TVEpisodeRowButton(
            ep: ep,
            title: episodeTitle(ep),
            stillURL: episodeStillURL(ep),
            headers: serverHeaders(for: episodeStillURL(ep)),
            progress: progressByEpisodeID[ep.id]
        ) {
            playEpisode(ep)
        }
    }

    /// This device's mark for each episode of this series, with Plex's newer
    /// mark laid over it, so an episode watched in Plex shows as watched or
    /// part way here too (Android ServerMarks, 2026-12-18). Empty for a movie.
    private var progressByEpisodeID: [String: WatchMark] {
        guard item.type == .series else { return [:] }
        // A server-only show: the server's own place in each episode, nothing of this device's.
        if serverKey != nil { return ServerShowSource.marks(Array(serverEpisodes.values)) }
        let seriesID = item.id
        var map: [String: WatchMark] = [:]
        for wp in allEpisodeProgress where wp.seriesID == seriesID {
            map[wp.vodID] = WatchMark(positionMs: Int64(wp.positionMs), durationMs: Int64(wp.durationMs),
                                      isFinished: wp.isFinished,
                                      updatedMs: Int64(wp.updatedAt.timeIntervalSince1970 * 1000))
        }
        for (id, server) in playlistWatch.serverMarks((fullSeries?.seasons ?? []).flatMap { $0.episodes.map(\.id) }) {
            if let merged = ServerMarks.merge(local: map[id], server: server) { map[id] = merged }
        }
        return map
    }

    /// Open on the season that holds the resume target, until the person
    /// picks one. `orFirst`: with no target, the first season.
    private func seatSelectedSeason(orFirst: Bool = false) {
        guard !seasonPicked, let series = fullSeries else { return }
        if let target = tvSeriesTarget,
           let idx = series.seasons.firstIndex(where: { $0.seasonNumber == target.episode.seasonNumber }) {
            selectedSeason = idx
        } else if orFirst, let idx = series.seasons.indices.first {
            selectedSeason = idx
        }
    }

    /// Changes when the seasons arrive or the resume target moves (a Plex
    /// mark read after the page opened).
    private var seasonSeatKey: String {
        "\(fullSeries?.seasons.count ?? 0)|\(tvSeriesTarget?.episode.id ?? "")"
    }

    // MARK: - Helpers

    /// One canonical title per episode, shared by the WatchProgress row,
    /// the player and the Continue Watching hero, so the same episode is
    /// never labeled three different ways depending on where it was
    /// launched from.
    private func episodeLaunchTitle(_ ep: VODEpisode) -> String {
        let own = ep.cleanedTitle(showName: item.name)
        let label = own.count > 2 ? own : "Episode \(ep.episodeNumber)"
        let code = String(format: "S%02dE%02d", ep.seasonNumber, ep.episodeNumber)
        return "\(item.name) \(code) \(label)"
    }

    /// `fromStart`: Play from Beginning, ignore the saved resume point.
    private func playEpisode(_ ep: VODEpisode, fromStart: Bool = false) {
        // A server-only show's episode plays from its server, which keeps its progress.
        if serverKey != nil {
            guard let found = serverEpisodes[ep.id] else { return }
            plexPlaying = PlexPlayTarget(item: found, startMs: fromStart ? 0 : found.viewOffsetMs, fromStart: fromStart)
            return
        }
        // v1.8.17: honor a picked version by pinning the episode URL to
        // the chosen provider account. Falls back to the default URL
        // (server priority + failover) when no version is selected.
        guard let url = versionedEpisodeURL(ep) ?? ep.streamURL else { return }
        // Stash the parent series ID into WatchProgress before playback starts.
        // The Top Shelf extension uses this to build a deep link that
        // navigates back to the series detail. The episode itself doesn't
        // have a standalone detail view to return to.
        // v1.6.8 (Codex A1): pass serverID through too so resume positions
        // don't collide across servers that share an episode ID.
        // v1.7.3 (Issue #19): also capture the rest of the series as an
        // "up next" queue so Continue Watching advances to the next
        // episode when this one finishes, with no later series fetch.
        // 2026-09-11: metadata ONLY. The old `save(positionMs: 0,
        // durationMs: 0, ...)` here was a full upsert, so every launch
        // from the detail sheet wiped the saved resume point and the
        // duration before `resolveAndLaunch` read them back - the
        // episode always restarted at zero and Continue Watching lost
        // its progress bar.
        let launchTitle = episodeLaunchTitle(ep)
        let upNext = upNextQueueJSON(after: ep)
        let stamp: @MainActor () -> Void = {
            WatchProgressManager.annotate(
                vodID: ep.id,
                title: launchTitle,
                posterURL: ep.posterURL?.absoluteString,
                vodType: "episode",
                serverID: ep.serverID.uuidString,
                seriesID: ep.seriesID,
                seasonNumber: ep.seasonNumber,
                episodeNumber: ep.episodeNumber,
                upNextQueue: upNext
            )
        }
        #if os(iOS)
        // Owner 2026-11-17: an episode started headless for an AirPlay
        // receiver that cannot play leaves no trace (no Continue Watching
        // row, no Currently Watching). The row is written by the first
        // position save instead, on the receiver or on this device.
        if AirPlayMonitor.shared.startWouldBeHeadless {
            WatchProgressManager.annotateWhenPlayed(vodID: ep.id, serverID: ep.serverID.uuidString, stamp)
        } else {
            stamp()
        }
        #else
        stamp()
        #endif
        Task {
            await resolveAndLaunch(
                url: url,
                title: launchTitle,
                vodID: ep.id,               // episode's own unique ID
                vodType: "episode",
                posterURL: ep.posterURL?.absoluteString,
                serverID: ep.serverID.uuidString,
                fromStart: fromStart,
                episodeInfo: episodeInfo(ep)
            )
        }
    }

    /// The same episode as `episodeLaunchTitle`, field by field, for the
    /// remote-session card and sheet. A provider title too short to stand
    /// is left out rather than replaced by "Episode N".
    private func episodeInfo(_ ep: VODEpisode) -> OnDemandEpisodeInfo {
        let own = ep.cleanedTitle(showName: item.name)
        return OnDemandEpisodeInfo(seriesName: item.name,
                                   seasonNumber: ep.seasonNumber,
                                   episodeNumber: ep.episodeNumber,
                                   episodeTitle: own.count > 2 ? own : nil)
    }

    /// v1.7.3 (Issue #19): flatten the loaded series into the episodes
    /// that come after `ep` (rest of the season, then later seasons),
    /// capped to a sane lookahead, encoded as a JSON `[UpNextEntry]` for
    /// `WatchProgress.upNextQueue`. Returns nil when the series isn't
    /// loaded or `ep` is the final episode.
    private func upNextQueueJSON(after ep: VODEpisode) -> String? {
        guard let series = fullSeries else { return nil }
        let ordered = series.seasons
            .sorted { $0.seasonNumber < $1.seasonNumber }
            .flatMap { $0.episodes.sorted { $0.episodeNumber < $1.episodeNumber } }
        guard let idx = ordered.firstIndex(where: { $0.id == ep.id }),
              idx + 1 < ordered.count else { return nil }
        let tail = ordered[(idx + 1)...].prefix(50).map {
            UpNextEntry(vodID: $0.id, title: $0.title,
                        posterURL: $0.posterURL?.absoluteString,
                        streamURL: $0.streamURL?.absoluteString,
                        seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber)
        }
        guard !tail.isEmpty,
              let data = try? JSONEncoder().encode(Array(tail)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - VOD version switching (v1.8.17, Dispatcharr Direct Connect)

    /// Authenticated API client for the item's server, nil unless the
    /// playlist is Dispatcharr Direct Connect (the only source where
    /// multi-provider versions exist - XC emulation collapses them
    /// server-side to the priority winner).
    private var versionAPI: DispatcharrAPI? {
        guard let server, server.type == .dispatcharrAPI else { return nil }
        return DispatcharrAPI(baseURL: server.effectiveBaseURL,
                              auth: .apiKey(server.effectiveApiKey),
                              userAgent: server.effectiveUserAgent,
                              authMode: server.dispatcharrHeaderMode)
    }

    /// Relation id -> picker label, uniqued. One account frequently carries
    /// SEVERAL copies of the same title (measured on a live server: Barbie
    /// had two rows from one account and two from another, all "4K"), so the
    /// raw "Account · Quality" label repeats and the rows become
    /// indistinguishable. Collisions get a trailing "(n)" in server order.
    private var versionLabels: [Int: String] {
        // Account + container, then whatever the server MEASURED for that
        // copy (resolution, codec, audio, bitrate). Nothing here is derived
        // from the provider's advertised title. Shared with the in-player
        // Switch Version rows (see VODVersionLabeler) so the two pickers
        // can never drift apart.
        VODVersionLabeler.labels(providers: versionProviders,
                                 media: versionMedia,
                                 learned: learnedVersionStreams)
    }

    private func label(for rel: DispatcharrVODProviderRelation) -> String {
        versionLabels[rel.id] ?? rel.displayLabel
    }

    /// Key for the remembered version choice: server + type + item.
    private var versionSelectionKey: String {
        VODVersionSelectionStore.storageKey(serverID: item.serverID,
                                            itemType: item.type == .series ? "series" : "movie",
                                            itemID: item.id)
    }

    /// Apply the user's remembered choice, if that copy still exists. A copy
    /// the provider dropped falls back to Auto rather than pinning a dead id.
    /// Also runs whenever the stored choice changes while this page is up
    /// (an in-player Switch Version or the AirPlay version fallback), so the
    /// Version row, Play, and Resume agree with what played (owner
    /// 2026-11-17).
    private func restoreRememberedVersion() {
        guard versionProviders.count > 1 else { return }
        let key = versionSelectionKey
        guard let savedID = VODVersionSelectionStore.selection(forKey: key) else {
            if selectedVersion != nil { selectedVersion = nil }
            return
        }
        // Series rows pin by account: an in-player episode switch stores
        // the ACCOUNT id (its rows are keyed that way), so match on the
        // recorded account pin first, then on the relation id.
        let match: DispatcharrVODProviderRelation?
        if item.type == .series, let account = VODVersionSelectionStore.accountPin(forKey: key) {
            match = versionProviders.first { $0.account.id == account }
        } else {
            match = versionProviders.first { $0.id == savedID }
        }
        if let match {
            if selectedVersion?.id != match.id {
                debugLog("[VOD-VERSION] detail page adopts the stored version \(match.id) for \(item.id)")
                selectedVersion = match
            }
        } else {
            VODVersionSelectionStore.setSelection(nil, forKey: key)
        }
    }

    /// Persist (or clear, for Auto) the user's pick so reopening the title
    /// keeps it. The pins are recorded too, so Resume (which replays a
    /// stored URL) plays the same copy.
    private func rememberVersion(_ rel: DispatcharrVODProviderRelation?) {
        selectedVersion = rel
        if let rel {
            VODVersionSelectionStore.setSelection(
                rel.id, forKey: versionSelectionKey,
                streamID: item.type == .movie ? rel.streamID.flatMap(Int.init) : nil,
                accountID: rel.account.id)
        } else {
            VODVersionSelectionStore.setSelection(nil, forKey: versionSelectionKey)
        }
    }

    private func loadVersionProviders() async {
        guard let api = versionAPI, let numericID = Int(item.id) else {
            // "Can't play other versions" (iPad 2026-10-07): say why the
            // Version row is absent instead of staying silent.
            debugLog("[VOD] versions: 0 for \(item.name) (no Dispatcharr API playlist or non-numeric id \(item.id), server type \(server?.type.rawValue ?? "none"))")
            return
        }
        do {
            switch item.type {
            case .movie:
                versionProviders = try await api.getMovieProviders(movieID: numericID)
            case .series:
                // Episodes pin by m3u_account_id only (a series relation id
                // does not address an episode row), so two relations from one
                // account would be two rows that play the same thing.
                var seenAccounts = Set<Int>()
                versionProviders = try await api.getSeriesProviders(seriesID: numericID)
                    .filter { seenAccounts.insert($0.account.id).inserted }
            case .episode:
                break
            }
            debugLog("[VOD] versions: \(versionProviders.count) for \(item.name)")
            if versionProviders.count > 1 {
                debugLog("[VOD-VERSION] \(item.type) \(item.id): \(versionProviders.count) provider copies, stored choice \(VODVersionSelectionStore.selection(forKey: versionSelectionKey).map(String.init) ?? "auto")")
                restoreRememberedVersion()
                refreshLearnedVersionStreams()
                await loadVersionMedia(movieID: numericID)
            }
        } catch {
            // Best-effort enrichment: older Dispatcharr versions lack the
            // endpoint; the row simply doesn't render.
            debugLog("[VOD-VERSION] providers load failed: \(error.localizedDescription)")
        }
    }

    /// Re-read the on-device measurements for the loaded copies. Cheap (one
    /// UserDefaults read), so it also runs after a player closes to pick up
    /// whatever that session just measured.
    private func refreshLearnedVersionStreams() {
        // Movies only. Series relations come from a different server table
        // whose primary keys can numerically collide with movie relation
        // keys, and only movies are ever recorded, so an unscoped lookup
        // could show a movie's codecs on a series row.
        guard item.type == .movie else {
            learnedVersionStreams = [:]
            return
        }
        var out: [Int: VODLearnedStream] = [:]
        for rel in versionProviders {
            if let learned = VODVersionMeasurementStore.lookup(optionID: rel.id) {
                out[rel.id] = learned
            }
        }
        learnedVersionStreams = out
    }

    /// Fill in each copy's MEASURED stream properties. Runs after the picker
    /// is already on screen because a copy the server has not inspected yet
    /// costs an upstream round trip. Concurrency is capped so opening a
    /// detail page never fans out a burst at the provider; failures just
    /// leave that row showing account + container.
    ///
    /// Movies only: the series `/providers/` rows describe the show, not an
    /// episode file, so there is nothing measured to attach to them.
    private func loadVersionMedia(movieID: Int) async {
        guard item.type == .movie, let api = versionAPI else { return }
        let relationIDs = versionProviders.map(\.id)
        await withTaskGroup(of: (Int, DispatcharrVODProviderMedia?).self) { group in
            var next = 0
            let maxConcurrent = 3
            func addTask() {
                guard next < relationIDs.count else { return }
                let relationID = relationIDs[next]
                next += 1
                group.addTask {
                    (relationID, try? await api.getMovieProviderMedia(movieID: movieID,
                                                                      relationID: relationID))
                }
            }
            for _ in 0..<min(maxConcurrent, relationIDs.count) { addTask() }
            for await (relationID, media) in group {
                if let media, media.hasAnyMeasurement {
                    versionMedia[relationID] = media
                }
                addTask()
            }
        }
        let measured = versionMedia.count
        debugLog("[VOD-VERSION] measured \(measured)/\(relationIDs.count) copies")
    }

    /// Movie URL honoring the picked version. Nil = no override (Auto).
    private func versionedMovieURL(_ movie: VODMovie) -> URL? {
        guard let sel = selectedVersion, let api = versionAPI,
              !movie.dispatcharrUUID.isEmpty else { return nil }
        return api.proxyMovieURL(uuid: movie.dispatcharrUUID,
                                 preferredStreamID: sel.streamID.flatMap(Int.init),
                                 m3uAccountID: sel.account.id)
    }

    /// Episode URL honoring the picked version (account pin only - the
    /// series relation's stream id doesn't apply to episode rows).
    private func versionedEpisodeURL(_ ep: VODEpisode) -> URL? {
        guard let sel = selectedVersion, let api = versionAPI,
              !ep.dispatcharrUUID.isEmpty else { return nil }
        return api.proxyEpisodeURL(uuid: ep.dispatcharrUUID, m3uAccountID: sel.account.id)
    }

    /// Options for the player's in-play "Switch Version" menu. Movies pin
    /// relation stream ids; episodes pin one option per distinct account.
    private func buildVersionOptions(movie: VODMovie?, episode: VODEpisode?) -> [VODVersionOption] {
        guard versionProviders.count > 1, let api = versionAPI else { return [] }
        if let movie, !movie.dispatcharrUUID.isEmpty {
            return VODVersionOption.movieOptions(providers: versionProviders,
                                                 movieUUID: movie.dispatcharrUUID,
                                                 api: api, label: { label(for: $0) })
        }
        if let episode, !episode.dispatcharrUUID.isEmpty {
            return VODVersionOption.episodeOptions(providers: versionProviders,
                                                   episodeUUID: episode.dispatcharrUUID, api: api)
        }
        return []
    }

    /// "Version" picker row. Renders only when the Dispatcharr server
    /// reports more than one provider copy. "Auto" (nil selection) keeps
    /// server-side priority + failover - the pre-feature default.
    /// Resolves any redirects in the proxy URL with auth headers before handing off to the player.
    /// Dispatcharr's /proxy/vod/* endpoints often redirect to a session-based or provider URL.
    /// The player follows redirects but can drop custom headers; resolving first avoids that.
    @MainActor
    /// `fromStart`: ignore any saved resume point (Play from Beginning).
    /// Passed per launch rather than held in view state so it cannot
    /// survive a re-render or a second sheet presentation.
    /// `serverID`: the resume key's server scope. Defaults to the item's
    /// own server so a movie keeps behaving as before; episodes pass
    /// their own so the lookup matches the row playEpisode stamped.
    /// Every Play on this page: asks Play Here / Play on <receiver> while a
    /// remote session is active (PlayWhereRouter, Logan 2026-10-06).
    private func resolveAndLaunch(url: URL, title: String, vodID: String? = nil,
                                  vodType: String = "movie", posterURL: String? = nil,
                                  serverID: String? = nil, fromStart: Bool = false,
                                  episodeInfo: OnDemandEpisodeInfo? = nil) async {
        PlayWhereRouter.shared.request(title: title, item: .nonLive) {
            Task {
                await launchPicked(url: url, title: title, vodID: vodID, vodType: vodType,
                                   posterURL: posterURL, serverID: serverID, fromStart: fromStart,
                                   episodeInfo: episodeInfo)
            }
        }
    }

    private func launchPicked(url: URL, title: String, vodID: String? = nil,
                              vodType: String = "movie", posterURL: String? = nil,
                              serverID: String? = nil, fromStart: Bool = false,
                              episodeInfo: OnDemandEpisodeInfo? = nil) async {
        let resumeServerID = serverID ?? item.serverID.uuidString
        playingTitle = title
        playingHeaders = serverHeaders()
        playingVodID = vodID ?? item.id  // default to movie id
        playingVodType = vodType
        playingPosterURL = posterURL

        // v1.8.17: hand the player pre-built URLs for every provider copy
        // so its Options menu can switch versions mid-play with zero API
        // knowledge. Empty for single-provider items and non-Dispatcharr
        // sources - the menu row hides itself.
        if vodType == "movie" {
            playingVersionOptions = buildVersionOptions(movie: fullMovie ?? item.movie, episode: nil)
            playingVersionOptionID = selectedVersion?.id
        } else {
            let ep = fullSeries?.seasons.flatMap(\.episodes).first { $0.id == (vodID ?? "") }
            playingVersionOptions = buildVersionOptions(movie: nil, episode: ep)
            // Episodes pin an ACCOUNT, not a file, so the options built above
            // are keyed by account id while the series-level pin is a relation
            // id. Map one to the other or the player's Switch Version menu can
            // never mark the copy in use (Logan, 2026-08-15, iPhone: the
            // submenu listed all three copies with no checkmark). Learned
            // measurements stay movies-only via the player's own vodType gate,
            // so feeding a real id here does not pollute that cache.
            playingVersionOptionID = selectedVersion?.account.id
        }

        var resolvedURL = url
        // A VOD URL saved before the playlist moved is rebuilt on the address
        // in use, or played without the key, or not at all with Xtream Codes
        // credentials in it (ServerConnection.keyedStream).
        if let server {
            guard let gated = server.keyedStream(url, headers: playingHeaders) else {
                debugLog("[STALE-ADDRESS] VOD play refused: its URL is on an address this playlist no longer uses")
                return
            }
            resolvedURL = gated.url
            playingHeaders = gated.headers
        }
        if let server, server.type == .dispatcharrAPI {
            isResolvingURL = true
            let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                     auth: .apiKey(server.effectiveApiKey),
                                     userAgent: server.effectiveUserAgent,
                                     authMode: server.dispatcharrHeaderMode)
            let start = resolvedURL
            resolvedURL = (try? await api.resolveFinalURLForPlayback(start, ownAddresses: server.ownAddresses)) ?? start
            isResolvingURL = false
            // Audit #38 parity (Android ee06e17): a session URL that resolved
            // OFF the server's own addresses (host and port) plays without
            // auth headers - the one-time session handle needs none, and the
            // API key must never be replayed to a foreign host, nor from
            // https to http (RedirectAuthPolicy). User-Agent stays (some
            // upstreams gate on it; it carries no secret).
            if !api.playbackKeepsSignIn(from: start, to: resolvedURL, ownAddresses: server.ownAddresses) {
                playingHeaders = playingHeaders.filter {
                    $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame
                }
            }
        }

        // v1.6.18, tear down any active live stream before mounting
        // the VOD/episode fullScreenCover. The MainTabView-level
        // player overlay persists across tab navigation (so a
        // minimized live channel keeps playing while the user is
        // in On Demand), and fullScreenCover layers on top WITHOUT
        // unmounting underneath. Without this stop() call, the
        // live mpv keeps decoding audio while the VOD mpv also
        // produces audio, two simultaneous streams. Same root
        // cause as the recording-playback fix in MyRecordingsView
        // (v1.6.18 user report from NicolaiVdS, Apple TV).
        //
        // v1.6.23, `NowPlayingManager.stop()` only clears
        // single-stream state (`playingItem`, `isMinimized`); when the
        // active session is `.multiview`, the `MultiviewStore` tiles
        // and their mpv coordinators stay mounted under the VOD
        // fullScreenCover, decode in the background, and contend with
        // the VOD on the GPU (jesmannstl, v1.6.23: live tile=666 KRCG
        // kept producing frames for 3+ minutes after VOD started, plus
        // visible VOD black-screen flickers). Route through
        // `PlayerSession.shared.exit()` instead, that resets the tile
        // store, flips `mode = .idle`, tears down `NowPlayingBridge`,
        // and also calls `NowPlayingManager.shared.stop()` at the end
        // so the single-stream case is still handled. Safe in
        // single-stream mode: the multiview-specific branches inside
        // `exit()` are guarded by `if let audioID = store.audioTileID`.
        PlayerSession.shared.exit()
        // TEST (AVPlayer VOD): the unified container path first; false =
        // engine off or non-VOD shape, mount the legacy cover unchanged.
        if PlayerSession.shared.beginVOD(
            title: title,
            streamURL: resolvedURL,
            headers: playingHeaders,
            posterURL: (playingPosterURL ?? item.posterURL?.absoluteString).flatMap { URL(string: $0) },
            vodID: playingVodID,
            serverID: resumeServerID,
            vodType: playingVodType,
            resumePositionMs: fromStart ? 0
                : WatchProgressManager.getResumePosition(vodID: playingVodID,
                                                         serverID: resumeServerID),
            versionOptions: playingVersionOptions,
            selectedVersionID: playingVersionOptionID,
            versionSelectionKey: versionSelectionKey,
            episodeInfo: episodeInfo) {
            isPlaying = true
            return
        }
        playingURL = IdentifiableURL(url: resolvedURL)
        isPlaying = true
    }

    /// The sign-in an image of this page needs: the playlist server's, or for a server-only title
    /// that of the media server the address is on (none for any other address, such as TMDB's).
    private func serverHeaders(for url: URL? = nil) -> [String: String] {
        if serverKey != nil { return mediaServer.serverImageHeaders(url) }
        guard let server else { return [:] }
        return server.authHeaders
    }

    /// A Related title's own playlist server's sign-in.
    private func playlistHeaders(of other: VODDisplayItem) -> [String: String] {
        servers.first { $0.id == other.serverID }?.authHeaders ?? [:]
    }

    private func metaRow(label: String, value: String) -> some View {
        // v1.6.12 (second pass): the previous fix used
        // `.frame(maxWidth: .infinity, alignment: .leading)` on the
        // value Text, which was the layout-cascade trigger, that
        // modifier propagates "ideal width = infinity" up through the
        // HStack → VStack → infoSection chain, and SwiftUI's eventual
        // clamp lands at a position that bleeds the leading edge past
        // the safe area. Solution: drop the maxWidth-infinity hint
        // entirely and rely on `.fixedSize(horizontal: false, vertical: true)`,
        // which lets the value Text accept whatever horizontal space
        // the HStack offers (no cascade) while still allowing it to
        // grow vertically for multi-line wrapping. Long cast lists
        // wrap correctly without any width hint upstream.
        HStack(alignment: .top, spacing: 8) {
            Text(label + ":")
                .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textTertiary))
                .frame(width: TextScale.grow(60, textScale), alignment: .leading)
            Text(value)
                .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textSecondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// When the provider supplied no poster, fall back to TMDB (opt-in).
    /// Prefers an exact tmdb_id lookup, else searches by title. Runs
    /// after loadDetail so any detail-fetched tmdb_id is available.
    @MainActor
    private func loadTMDBPosterIfNeeded() async {
        guard item.posterURL == nil, tmdbPosterURL == nil,
              TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        let isMovie = (item.type != .series)
        let tmdbID = item.movie?.tmdbID ?? item.series?.tmdbID
            ?? fullMovie?.tmdbID ?? fullSeries?.tmdbID
        var url: URL?
        if let id = tmdbID, !id.isEmpty {
            url = await TMDBService.posterURL(forTMDBID: id, isMovie: isMovie, apiKey: apiKey)
        }
        if url == nil, !item.name.isEmpty {
            url = await TMDBService.posterURL(forTitle: item.displayName, apiKey: apiKey)
        }
        if let url { tmdbPosterURL = url }
        tmdbLookupDone = true
    }

    /// TMDB text-metadata backfill (Android parity, dossier Part 1
    /// section 2). Fires once per screen entry, only when the opt-in is
    /// on, a key exists, AND at least one of plot/genre/cast/director is
    /// still blank after the server's own enrichment settled (the caller
    /// awaits loadDetail() first). Exact tmdb_id wins; title search
    /// rescues stale or absent provider ids. Country is never backfilled.
    private func loadTMDBDetailsIfNeeded() async {
        // Episode-typed items (reachable via global Search) have no
        // movie/series payload; a title search with an episode display
        // name risks matching the wrong show entirely.
        guard item.type == .movie || item.type == .series else { return }
        guard tmdbDetails == nil,
              TMDBPosters.isEnabled,
              let apiKey = TMDBPosters.apiKey else { return }
        let plot = fullMovie?.plot ?? fullSeries?.plot ?? ""
        let genre = fullMovie?.genre ?? fullSeries?.genre ?? ""
        let cast = fullMovie?.cast ?? fullSeries?.cast ?? ""
        let director = fullMovie?.director ?? fullSeries?.director ?? ""
        let missingMeta = plot.isEmpty || genre.isEmpty || cast.isEmpty || director.isEmpty
        // With a key TMDB is the priority (Logan 2026-09-04), so fetch on
        // the redesigned pages regardless; elsewhere only fill blanks.
        // TMDB is the source of truth once matched (Logan 2026-11-03), so
        // fetch whenever the opt-in is on, not only to fill blanks.
        _ = missingMeta

        let isMovie = item.type == .movie
        // fullMovie/fullSeries already merged provider-info over the list
        // row (provider wins), so prefer their id, then the raw row's.
        let tmdbID = [fullMovie?.tmdbID, fullSeries?.tmdbID,
                      item.movie?.tmdbID, item.series?.tmdbID]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        if let id = tmdbID,
           let details = await TMDBService.details(forTMDBID: id, isMovie: isMovie, apiKey: apiKey) {
            tmdbDetails = details
            return
        }
        guard !item.name.isEmpty else { return }
        tmdbDetails = await TMDBService.details(forTitle: item.tmdbSearchTitle, isMovie: isMovie, apiKey: apiKey)
    }

    /// Structured credits for the Cast & Crew strip. Same settled gate as
    /// the details backfill (runs after loadDetail()), same once-per-entry
    /// behavior, but NO missing-metadata condition: server text strings
    /// can never supply headshots.
    private func loadTMDBCreditsIfNeeded() async {
        // Same episode guard as the details backfill above.
        guard item.type == .movie || item.type == .series else { return }
        guard tmdbCredits == nil,
              TMDBPosters.isEnabled,
              let apiKey = TMDBPosters.apiKey else { return }
        let isMovie = item.type == .movie
        let tmdbID = [fullMovie?.tmdbID, fullSeries?.tmdbID,
                      item.movie?.tmdbID, item.series?.tmdbID]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        if let id = tmdbID,
           let credits = await TMDBService.credits(forTMDBID: id, isMovie: isMovie, apiKey: apiKey) {
            tmdbCredits = credits
            return
        }
        guard !item.name.isEmpty else { return }
        tmdbCredits = await TMDBService.credits(forTitle: item.displayName, isMovie: isMovie, apiKey: apiKey)
    }

    /// Combined people list for the strip: cast first, then directors,
    /// deduped by person id, so an actor-director appears once with their
    /// character name.
    private var castCrewPeople: [TMDBPerson] {
        guard let credits = tmdbCredits else { return [] }
        var seen = Set<String>()
        return (credits.cast + credits.directors).filter { seen.insert($0.id).inserted }
    }

    // MARK: - Cast & Crew strip
    /// Series page row: main cast, then the highlighted episode's guest
    /// stars, then crew (creators, director, writers) last, the way Emby
    /// and Plex order it (Logan 2026-09-04). One row, not two.
    private var rowPeople: (title: String, people: [TMDBPerson]) {
        let crewRoles: Set<String> = ["Creator", "Director", "Writer", "Teleplay", "Story"]
        let mainCast = castCrewPeople.filter { !crewRoles.contains($0.role ?? "") }
        let mainCrew = castCrewPeople.filter { crewRoles.contains($0.role ?? "") }
        var title = "Cast & Crew"
        var ordered: [TMDBPerson] = mainCast + mainCrew
        #if os(tvOS)
        if usesTVMovieLayout, item.type == .series,
           let series = fullSeries, selectedSeason < series.seasons.count,
           let id = peopleEpisodeID,
           let ep = series.seasons[selectedSeason].episodes.first(where: { $0.id == id }),
           let info = info(for: ep) {
            title = "Cast & Crew · Episode \(ep.episodeNumber)"
            ordered = mainCast + info.guestStars + info.crew + mainCrew
        }
        #endif
        var seen = Set<String>()
        return (title, ordered.filter { seen.insert($0.id).inserted })
    }

    @ViewBuilder
    private var castCrewSection: some View {
        let row = rowPeople
        if !row.people.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(row.title)
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, usesTVMovieLayout ? 56 : 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: usesTVMovieLayout ? 24 : 12) {
                        ForEach(row.people) { person in
                            PersonCard(person: person) { bioPerson = person }
                        }
                    }
                    .padding(.horizontal, usesTVMovieLayout ? 56 : 16)
                    // Headroom for the tvOS focus scale so the focused card is
                    // not clipped by the scroll view. 12 was measured too small:
                    // .card grows a ~366pt card by roughly a tenth, which is
                    // ~18pt past each edge before its lift and shadow, so the
                    // focused card's role line was cut off (Logan, 2026-08-15).
                    #if os(tvOS)
                    .padding(.vertical, 36)
                    #else
                    .padding(.vertical, 12)
                    #endif
                }
            }
            .padding(.bottom, 8)
            #if os(tvOS)
            // Play sits far above the non-focusable info band and is
            // horizontally offset, so a geometric D-pad Up from a cast card
            // can never reach it. Make the strip a focus section and intercept
            // Up to drive focus to Play directly. Other directions fall
            // through to normal navigation (onMoveCommand on a focusSection is
            // additive; it does not block default focus movement). Movie only;
            // series Play lives on the episode rows.
            .focusSection()
            .onMoveCommand { direction in
                if direction == .up, item.type == .movie {
                    playFocused = true
                }
            }
            #endif
        }
    }

    /// Resolve a Known For tile against the user's library and push the
    /// match. Returns false when the title is not in the library (the
    /// sheet shows the miss message). On success the sheet is dismissed
    /// first so remote Back from the pushed title returns here with the
    /// sheet closed.
    private func resolveKnownFor(_ kf: TMDBKnownForItem) async -> Bool {
        guard let hit = await VODStore.shared.resolveKnownForItem(kf, server: server) else {
            return false
        }
        bioPerson = nil
        // Let the sheet dismissal settle before pushing, so the navigation
        // transition does not race the modal teardown.
        try? await Task.sleep(for: .milliseconds(350))
        pushDetail(hit)
        return true
    }

    /// Lets Plex, when connected, find its copy of this title so progress is reported and resumed.
    private func noteMediaServerOpened() {
        guard serverKey == nil, MediaServerManager.shared.serverConnected else { return }
        switch item.type {
        case .movie:
            let movie = fullMovie ?? item.movie
            MediaPlaylistWatch.shared.noteMovie(vodID: item.id, title: item.name, releaseYear: item.releaseYear, tmdbId: movie?.tmdbID)
        case .series:
            guard let series = fullSeries ?? item.series else { return }
            let refs = series.seasons.flatMap { $0.episodes }.map {
                PlaylistEpisode(id: $0.id, title: episodeLaunchTitle($0), posterURL: $0.posterURL?.absoluteString,
                                streamURL: $0.streamURL?.absoluteString, season: $0.seasonNumber, episode: $0.episodeNumber)
            }
            MediaPlaylistWatch.shared.noteSeries(seriesID: item.id, serverID: item.serverID.uuidString, title: item.name, releaseYear: item.releaseYear,
                                                 tmdbId: series.tmdbID, refs: refs)
        case .episode:
            break
        }
    }

    private func loadDetail() async {
        if let serverKey {
            await loadServerTitle(serverKey)
            return
        }
        guard let server else { return }

        switch item.type {
        case .movie:
            // Two-phase render: show the slim list-time data
            // immediately, then upgrade fields when the rich
            // `/provider-info/` payload returns. Dispatcharr's
            // provider-info endpoint is server-side throttled to
            // 24h per movie, but the FIRST call for a movie that
            // hasn't been visited yet synchronously triggers an
            // upstream Xtream fetch (`refresh_movie_advanced_data`),
            // which can take several seconds. By rendering
            // `item.movie` first we keep the initial frame instant
            // and let SwiftUI animate the new fields in when they
            // arrive.
            //
            // v1.6.16.x: route through `MovieDetailCache` so the
            // detached fetch survives view cancellation (iCloud
            // sync, back-out + reopen, ancestor re-render) and
            // subsequent opens hit the cache instantly. Same
            // pattern as `SeriesDetailCache`, ported for parity.
            fullMovie = item.movie
            if let existing = item.movie {
                // Cache fast-path
                if let cached = MovieDetailCache.entries[existing.id] {
                    fullMovie = cached
                    debugLog("[VOD-Movie] view path used cache id=\(existing.id)")
                    return
                }
                let snap = server.snapshot
                if let enriched = await MovieDetailCache.loadIfNeeded(existing: existing, server: snap),
                   enriched != existing {
                    fullMovie = enriched
                }
            }
        case .series:
            guard fullSeries == nil else { return }
            // v1.6.12: render the slim list-time series instantly so
            // the user sees the basics (poster, title, year, plot,
            // genre) without waiting for the network. The detail
            // fetch then enriches with cast/director/backdrop/
            // trailer/TMDB-id, mirroring the movie two-phase render.
            //
            // v1.6.16: ALWAYS flip `isLoadingDetail` to true while
            // the series-detail fetch is in flight, even if the
            // list-time preview is present. The preview only carries
            // metadata (poster, title, plot), NO seasons / episodes.
            // Pre-1.6.16 the episode section silently rendered empty
            // while the fetch was running, which on Dispatcharr +
            // large series (One Piece, etc.) left the user staring
            // at an empty list for minutes with no spinner. The
            // workaround was "open the series, back out, open it
            // again" because the second open used Dispatcharr's
            // warm server-side cache. Now the section shows a
            // ProgressView until seasons populate, regardless of
            // preview state, so the user has clear feedback that
            // episodes are loading.
            // v1.6.16.x: route through `SeriesDetailCache` so the
            // network fetch survives this view's lifecycle. The
            // detached task spawned inside `loadIfNeeded` continues
            // running even when SwiftUI cancels our `.task` on the
            // user backing out, an iCloud-sync server-list refresh,
            // or any other ancestor re-render. On a re-mount the
            // cache hit returns the result instantly.
            //
            // Render the slim preview first so the hero / metadata
            // are visible while the episode fetch is in flight.
            if let preview = item.series, fullSeries == nil {
                fullSeries = preview
            }
            // Cache fast-path: if we've already fetched this series
            // in a previous mount of this view (or a sibling),
            // skip the spinner and go straight to seasons.
            if let cached = SeriesDetailCache.entries[item.id] {
                fullSeries = cached
                if !cached.seasons.isEmpty { seatSelectedSeason(orFirst: true) }
                debugLog("[VOD-Series] view path used cache id=\(item.id) seasons=\(cached.seasons.count)")
                return
            }
            isLoadingDetail = true
            let snap = server.snapshot
            let fetchStart = Date()
            debugLog("[VOD-Series] fetchStart id=\(item.id) name=\(item.name) hasPreview=\(item.series != nil)")
            let enriched = await SeriesDetailCache.loadIfNeeded(seriesID: item.id,
                                                                 server: snap,
                                                                 existing: item.series)
            // The view's `.task` may have been cancelled while we
            // were awaiting the detached fetch. If so, the writes
            // below are no-ops (the @State storage is destroyed),
            // and the cache will be populated by the detached task
            // anyway, the next view mount picks up the fast path.
            let elapsedMs = Int(Date().timeIntervalSince(fetchStart) * 1000)
            if let enriched {
                fullSeries = enriched
                debugLog("[VOD-Series] fetchOK id=\(item.id) elapsed=\(elapsedMs)ms seasons=\(enriched.seasons.count) episodes=\(enriched.seasons.reduce(0) { $0 + $1.episodes.count })")
            } else {
                debugLog("[VOD-Series] fetchNIL id=\(item.id) elapsed=\(elapsedMs)ms, fullSeries stays at preview (seasons=\(fullSeries?.seasons.count ?? 0))")
            }
            isLoadingDetail = false
            seatSelectedSeason(orFirst: true)
        case .episode:
            break
        }
    }
}

// MARK: - Titles only a media server has

extension VODDetailView {
    /// Reads a server-only title from its server: the title, and a show's episodes with the
    /// server's place in each. Run again after a play, so the next episode and progress move on.
    @MainActor
    fileprivate func loadServerTitle(_ key: String) async {
        let isMovie = item.type == .movie
        if fullMovie == nil, let preview = item.movie { fullMovie = preview }
        if fullSeries == nil, let preview = item.series { fullSeries = preview }
        let known = serverTitle ?? mediaServer.library.find(key, isMovie: isMovie)
        if var full = await mediaServer.fullItem(key) {
            if full.tmdbId == nil { full.tmdbId = known?.tmdbId }
            if full.thumb == nil { full.thumb = known?.thumb }
            serverTitle = full
        } else if serverTitle == nil {
            serverTitle = known
        }
        guard let title = serverTitle else {
            serverEpisodesFailed = !isMovie
            return
        }
        if isMovie {
            fullMovie = ServerTitleItems.movie(title, pageID: item.id)
            return
        }
        if fullSeries?.seasons.isEmpty ?? true { isLoadingDetail = true }
        let found = await mediaServer.episodes(of: title)
        isLoadingDetail = false
        guard let found else {
            serverEpisodesFailed = serverEpisodes.isEmpty
            return
        }
        serverEpisodesFailed = false
        serverEpisodes = Dictionary(found.map { ($0.ratingKey, $0) }) { first, _ in first }
        fullSeries = ServerTitleItems.series(title, pageID: item.id, episodes: found)
        seatSelectedSeason(orFirst: true)
        if mediaServer.seerrConnected, let id = title.tmdbId.flatMap(Int.init) {
            serverSeerrDetail = await mediaServer.detail(tmdbId: id, isMovie: false)
        }
    }

    /// Asks the request server for the seasons its server lacks, as the server's own page did.
    fileprivate func requestMissingSeasons(_ d: SeerrDetail) async {
        let missing = d.seasons.filter(\.requestable).map(\.number)
        let result = await mediaServer.request(tmdbId: d.title.tmdbId, isMovie: false, seasons: missing)
        serverRequestNote = MSRequestCopy.result(result)
        serverSeerrDetail = await mediaServer.detail(tmdbId: d.title.tmdbId, isMovie: false)
    }

    /// The show's server did not answer: said so, with Retry. And what a request just did.
    @ViewBuilder
    fileprivate var serverEpisodesRetry: some View {
        if let note = serverRequestNote {
            Text(note).scaledFont(.footnote).foregroundColor(Color.contrastText(.textSecondary))
                .padding(.horizontal, usesTVMovieLayout ? 56 : 16)
                .padding(.top, 8)
        }
        if serverEpisodesFailed, let serverKey, fullSeries?.seasons.isEmpty ?? true {
            noAnswer("\(ServerRef.label(of: serverKey)) did not answer, so the episodes could not be shown.") {
                mediaServer.retryServer(of: serverKey)
                await loadServerTitle(serverKey)
            }
        }
        // Another server that has the show: without its episodes it has no play button above.
        let silent = titleSources.silent.filter { ServerRef.tag(of: $0) != serverTag }
        if let text = MediaServerCopy.noAnswer(silent.map(ServerRef.tag(of:)), "episodes") {
            noAnswer(text) {
                silent.forEach { mediaServer.retryServer(of: $0) }
                await loadTitleSources()
            }
        }
    }

    private func noAnswer(_ text: String, retry: @escaping @MainActor () async -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).scaledFont(.callout).foregroundColor(Color.contrastText(.textSecondary))
            Button("Retry") { Task { await retry() } }
        }
        .padding(.horizontal, usesTVMovieLayout ? 56 : 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Episode Row with tvOS Focus

/// Extracted into its own view so it can own a @FocusState for per-row focus highlighting.
private struct TVEpisodeRowButton: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let ep: VODEpisode
    /// The provider's title when usable, else TMDB's, else "Episode N".
    let title: String
    /// TMDB still first, else the provider thumbnail (`ep.posterURL`).
    let stillURL: URL?
    let headers: [String: String]
    /// Optional resume/watched state. v1.6.8: lets the row surface a
    /// "Currently Watching" / "Watched" pill badge so users arriving
    /// at a series detail page (especially from a Top Shelf
    /// deep-link after cross-device sync) can see at a glance which
    /// episode they're in the middle of without scrubbing the list.
    let progress: WatchMark?
    let action: () -> Void

    #if os(tvOS)
    @FocusState private var isFocused: Bool
    #endif

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                AuthPosterImage(url: stillURL, headers: headers)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 96, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text("E\(ep.episodeNumber) · \(title)")
                        .scaledFont(.bodyMedium.weight(.semibold)).foregroundColor(.textPrimary)
                        .lineLimit(1)
                    // v1.6.16.x: metadata strip, duration · air date ·
                    // rating. Mirrors what Dispatcharr's web UI shows
                    // in its episode rows (Duration / Date columns)
                    // plus the per-episode TMDB rating which is
                    // valuable on tvOS where users browse with the
                    // Siri Remote and can't easily scrub plots.
                    // Each piece is independently optional, empty
                    // ones are skipped, separators only render
                    // between non-empty pieces, so a sparse row
                    // (e.g. only duration set) doesn't show a
                    // dangling " · " divider.
                    let pieces: [String] = [
                        ep.duration,
                        ep.displayAirDate,
                        ep.displayRating.isEmpty ? "" : "★ \(ep.displayRating)"
                    ].filter { !$0.isEmpty }
                    if !pieces.isEmpty {
                        Text(pieces.joined(separator: " · "))
                            .scaledFont(.labelSmall.subtext())
                            .foregroundColor(Color.contrastText(.textSecondary.opacity(0.85)))
                            .lineLimit(1)
                    }
                    if !ep.plot.isEmpty {
                        Text(ep.plot)
                            .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textSecondary))
                            .lineLimit(2)
                    }
                    // Progress pill + timeline, only rendered when
                    // there's a WatchProgress row for this episode.
                    // Finished episodes get a muted "Watched" chip
                    // (no timeline, the pill itself communicates
                    // completion); in-progress episodes get the
                    // accent "Currently Watching" chip plus a thin
                    // accent-tinted progress bar + percentage so
                    // users can tell how far in they were without
                    // resuming. Sizes are platform-specific,
                    // v1.6.8 feedback bumped the tvOS font +
                    // padding 50% larger for 10-foot readability.
                    if let progress {
                        #if os(tvOS)
                        let iconSize: CGFloat = 15
                        let textSize: CGFloat = 17
                        let hPadding: CGFloat = 12
                        let vPadding: CGFloat = 5
                        let barMaxWidth: CGFloat = 360
                        let barHeight: CGFloat = 5
                        let pctTextSize: CGFloat = 15
                        #else
                        let iconSize: CGFloat = 10
                        let textSize: CGFloat = 11
                        let hPadding: CGFloat = 8
                        let vPadding: CGFloat = 3
                        let barMaxWidth: CGFloat = 240
                        let barHeight: CGFloat = 3
                        let pctTextSize: CGFloat = 10
                        #endif

                        HStack(spacing: 4) {
                            Image(systemName: progress.isFinished
                                  ? "checkmark.circle.fill"
                                  : "play.circle.fill")
                                .scaledFont(.system(size: iconSize, weight: .semibold))
                            Text(progress.isFinished ? "Watched" : "Currently Watching")
                                .scaledFont(.system(size: textSize, weight: .semibold))
                        }
                        .foregroundColor(progress.isFinished ? .textSecondary : .white)
                        .padding(.horizontal, hPadding)
                        .padding(.vertical, vPadding)
                        .background(
                            Capsule().fill(progress.isFinished
                                           ? Color.elevatedBackground
                                           : Color.accentPrimary)
                        )

                        // Linear timeline. Shown only for in-progress
                        // episodes with a usable duration, some
                        // episode rows persist with `durationMs == 0`
                        // because playback was stopped before mpv
                        // reported a duration, and rendering a 0-based
                        // percentage would lie to the user.
                        if !progress.isFinished, progress.durationMs > 0 {
                            let pct = max(0.0, min(1.0,
                                Double(progress.positionMs) / Double(progress.durationMs)))
                            HStack(spacing: 8) {
                                ProgressView(value: pct)
                                    .progressViewStyle(.linear)
                                    .tint(.accentPrimary)
                                    .frame(maxWidth: barMaxWidth)
                                    .scaleEffect(x: 1.0, y: barHeight / 3.0, anchor: .center)
                                Text("\(Int(pct * 100))%")
                                    .scaledFont(.system(size: pctTextSize, weight: .semibold))
                                    .foregroundColor(Color.contrastText(.textSecondary))
                            }
                            .padding(.top, 2)
                        }
                    }
                }

                Spacer()

                Image(systemName: "play.circle.fill")
                    .scaledFont(.system(size: 22))
                    .foregroundColor(.accentPrimary.opacity(0.7))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            #if os(tvOS)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isFocused ? Color.elevatedBackground : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isFocused ? Color.accentPrimary : .clear, lineWidth: 3)
            )
            .shadow(color: isFocused ? Color.accentPrimary.opacity(0.45) : .clear,
                    radius: isFocused ? 16 : 0, y: 4)
            .scaleEffect(isFocused ? 1.045 : 1.0)
            .animation(.easeInOut(duration: 0.18), value: isFocused)
            #endif
        }
        #if os(tvOS)
        // Row draws its own focus highlight above, so suppress the
        // button style's ring to avoid a second nested rectangle.
        .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
        .focused($isFocused)
        #else
        .buttonStyle(.plain)
        #endif
    }
}

// MARK: - Play Button with tvOS Focus

/// Extracted so it can own a @FocusState for clear focus highlighting on the Play CTA.

/// Root NavigationStack push for nested VOD detail pushes (see pushDetail).
/// Stable handle for nested pushes. A class so its identity never changes:
/// injecting a fresh closure on every owner body pass invalidated the whole
/// pushed detail subtree (review 2026-09-04).
@MainActor
final class VODPushRouter {
    var push: (VODDisplayItem) -> Void = { _ in }
    nonisolated init() {}
}

struct VODPushHandlerKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: VODPushRouter? = nil
}

extension EnvironmentValues {
    var vodPushHandler: VODPushRouter? {
        get { self[VODPushHandlerKey.self] }
        set { self[VODPushHandlerKey.self] = newValue }
    }
}

#if os(tvOS)
/// Episode card for the series page: 16:9 still with the episode number,
/// a progress bar and a watched check, title and duration underneath.
private struct TVEpisodeCard: View {
    @ObservedObject private var playlistWatch = MediaPlaylistWatch.shared
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let episode: VODEpisode
    let title: String
    let stillURL: URL?
    let headers: [String: String]
    let progress: WatchMark?
    let action: () -> Void

    private var fraction: Double {
        guard let p = progress, p.durationMs > 0 else { return 0 }
        return min(1, Double(p.positionMs) / Double(p.durationMs))
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    AuthPosterImage(url: stillURL, headers: headers, placeholder: .elevatedBackground)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 360, height: 203)
                        .clipped()
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    Text("E\(episode.episodeNumber)")
                        .scaledFont(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(10)
                    if let p = progress, !p.isFinished, fraction > 0 {
                        GeometryReader { g in
                            Rectangle().fill(Color.accentPrimary)
                                .frame(width: g.size.width * fraction, height: 5)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }
                .frame(width: 360, height: 203)
                .overlay(alignment: .topTrailing) {
                    if progress?.isFinished == true || MediaPlaylistWatch.shared.serverWatched(episode.id) {
                        Image(systemName: "checkmark.circle.fill")
                            .scaledFont(.system(size: 24, weight: .semibold))
                            .foregroundColor(.accentPrimary)
                            .padding(8)
                            .background(Circle().fill(Color.black.opacity(0.45)))
                            .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(title)
                    .scaledFont(.labelMedium)
                    .foregroundColor(.textPrimary)
                    .lineLimit(1)
                let pieces = [episode.duration, episode.displayAirDate].filter { !$0.isEmpty }
                if !pieces.isEmpty {
                    Text(pieces.joined(separator: " · "))
                        .scaledFont(.labelSmall.subtext())
                        .foregroundColor(Color.contrastText(.textTertiary))
                        .lineLimit(1)
                }
            }
            .frame(width: 360, alignment: .leading)
        }
        .buttonStyle(MoviesPosterFocusStyle())
    }
}
#endif

// MARK: - Identifiable URL wrapper (avoids global retroactive conformance on URL)
struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

// MARK: - Cast & Crew person card

/// One headshot card in the Cast & Crew strip. tvOS sizes are roughly
/// double the Android dp values (the Android TV design canvas is 960x540dp
/// against tvOS's 1920x1080pt).
private struct PersonCard: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let person: TMDBPerson
    let onSelect: () -> Void

    #if os(tvOS)
    private let cardWidth: CGFloat = 200
    #else
    private let cardWidth: CGFloat = 90
    #endif

    var body: some View {
        #if os(tvOS)
        // Emby-style (Logan 2026-09-04): the photo is the focusable card and
        // the labels sit centered beneath it, outside the card, so text is
        // never clipped against the card edge.
        // 28, not 10: .card focus scales the 300pt photo by about a tenth,
        // so its bottom edge grew ~15pt plus lift over the name line.
        VStack(spacing: 28) {
            Button(action: onSelect) {
                photo
            }
            .buttonStyle(.card)
            VStack(spacing: 2) {
                Text(person.name)
                    .scaledFont(.labelMedium)
                    .foregroundColor(.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let role = person.role {
                    Text(role)
                        .scaledFont(.labelSmall.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                Spacer(minLength: 0)
            }
            .frame(width: cardWidth, height: 86, alignment: .top)
        }
        .frame(width: cardWidth)
        #else
        // Name and role centered under the photo, like tvOS (Logan 2026-09-10).
        Button(action: onSelect) {
            VStack(alignment: .center, spacing: 6) {
                photo
                VStack(alignment: .center, spacing: 2) {
                    Text(person.name)
                        .scaledFont(.labelMedium)
                        .foregroundColor(.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let role = person.role {
                        Text(role)
                            .scaledFont(.labelSmall.subtext())
                            .foregroundColor(Color.contrastText(.textSecondary))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(width: cardWidth)
        }
        .buttonStyle(.plain)
        #endif
    }

    private var photo: some View {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.elevatedBackground.opacity(0.55))
                    if let url = TMDBService.profileImageURL(path: person.profilePath, size: "w342") {
                        // Downsampled off the main thread (AsyncImage decoded
                        // each full file on main: cast strip stutter 2026-09-05).
                        AuthPosterImage(url: url, placeholder: .clear, maxPixel: 640)
                            .aspectRatio(contentMode: .fill)
                    } else {
                        personGlyph
                    }
                }
                .frame(width: cardWidth, height: cardWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var personGlyph: some View {
        Image(systemName: "person.fill")
            .scaledFont(.system(size: 32))
            .foregroundColor(Color.contrastText(.textTertiary))
    }
}

// MARK: - Person bio sheet

/// TMDB person biography sheet (Android parity: PersonBioDialog). Opens
/// from a Cast & Crew card; the fetch is lazy (fired on present) so
/// browsing the strip costs nothing until a card is picked. The header
/// name and headshot show immediately from the tapped TMDBPerson while
/// the bio loads. The Close button stays pinned below the scrolling body
/// so long biographies never push it off-screen for remote users.
private struct PersonBioSheet: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let person: TMDBPerson
    /// Parent-supplied Known For resolver: returns false when the title
    /// is not in the user's library (the sheet shows the miss message);
    /// on success the parent dismisses this sheet and pushes the title.
    let resolve: (TMDBKnownForItem) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var bio: TMDBPersonBio?
    @State private var loaded = false
    /// Double-fire latch: a Known For resolve can hit the network; a
    /// second press while one is in flight would stack two pushes.
    @State private var resolving = false
    @State private var missText: String?

    #if os(tvOS)
    private let headshotWidth: CGFloat = 300
    private let tileWidth: CGFloat = 170
    #else
    private let headshotWidth: CGFloat = 140
    private let tileWidth: CGFloat = 96
    #endif

    var body: some View {
        #if os(tvOS)
        tvBody
        #else
        phoneBody
        #endif
    }

    #if os(tvOS)
    @State private var tvQRLink: IdentifiableURL?

    /// Apple TV person page (Movies tab redesign, 2026-09-04): full-screen
    /// on the page background, headshot beside name / dates / biography,
    /// TMDB as a button that opens the QR overlay, Known For as poster
    /// cards in the Movies tab style, Close in the action row.
    private var tvBody: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HStack(alignment: .top, spacing: 36) {
                        headshot
                        VStack(alignment: .leading, spacing: 14) {
                            Text(bio?.name ?? person.name)
                                .scaledFont(.displayMedium)
                                .foregroundColor(.textPrimary)
                                .lineLimit(2)
                            tvLifeLine
                            if !loaded {
                                ProgressView()
                            } else if let text = bio?.biography {
                                Text(text)
                                    .scaledFont(.bodySmall.subtext())
                                    .foregroundColor(Color.contrastText(.textSecondary))
                                    .lineLimit(9)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("No biography available.")
                                    .scaledFont(.bodyMedium.subtext())
                                    .foregroundColor(Color.contrastText(.textTertiary))
                            }
                            HStack(spacing: 12) {
                                MoviesHeroButton(title: "Close", systemImage: "xmark", isPrimary: true) { dismiss() }
                                if let personURL = URL(string: "https://www.themoviedb.org/person/\(person.id)") {
                                    MoviesHeroButton(title: "TMDB", systemImage: "info.circle.fill", isPrimary: false) {
                                        tvQRLink = IdentifiableURL(url: personURL)
                                    }
                                }
                                if let missText {
                                    Text(missText)
                                        .scaledFont(.bodyMedium)
                                        .foregroundColor(.statusWarning)
                                        .transition(.opacity)
                                        .padding(.leading, 8)
                                }
                            }
                            .padding(.top, 6)
                            .focusSection()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 56)
                    tvKnownForStrip
                }
                .padding(.top, 40)
                .padding(.bottom, 60)
            }
        }
        .onExitCommand { dismiss() }
        .sheet(item: $tvQRLink) { wrapper in
            TVQRLinkSheet(link: TVQRLink(title: bio?.name ?? person.name, url: wrapper.url.absoluteString),
                          subtitle: "Scan with your phone to view this person on TMDB.")
        }
        .task(id: person.id) {
            guard TMDBPosters.isEnabled, let key = TMDBPosters.apiKey else {
                loaded = true
                return
            }
            bio = await TMDBService.personBio(forID: person.id, apiKey: key)
            loaded = true
        }
    }

    /// "Born Jun 13, 1990 · London, UK" and, when present, "Died ...".
    @ViewBuilder
    private var tvLifeLine: some View {
        let born = bio?.birthday.map(Self.formatBioDate) ?? ""
        let place = bio?.placeOfBirth ?? ""
        let died = bio?.deathday.map(Self.formatBioDate) ?? ""
        if !born.isEmpty || !place.isEmpty || !died.isEmpty {
            HStack(spacing: 10) {
                if !born.isEmpty { Text("Born \(born)") }
                if !born.isEmpty, !place.isEmpty { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                if !place.isEmpty { Text(place) }
                if !died.isEmpty {
                    if !born.isEmpty || !place.isEmpty { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                    Text("Died \(died)")
                }
            }
            .scaledFont(.system(size: 22, weight: .medium).subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private var tvKnownForStrip: some View {
        if let items = bio?.knownFor, !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Known For")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, 56)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 32) {
                        ForEach(items) { item in
                            Button { tapKnownFor(item) } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Color.elevatedBackground.opacity(0.55))
                                        if let url = TMDBService.profileImageURL(path: item.posterPath, size: "w342") {
                                            AuthPosterImage(url: url, placeholder: .clear, maxPixel: 640)
                                                .aspectRatio(contentMode: .fill)
                                        }
                                    }
                                    .frame(width: 200, height: 300)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(item.title)
                                        .scaledFont(.labelMedium.subtext())
                                        .foregroundColor(Color.contrastText(.textSecondary))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: .infinity)
                                }
                                .frame(width: 200)
                            }
                            .buttonStyle(MoviesPosterFocusStyle())
                        }
                    }
                    .padding(.horizontal, 56)
                    .padding(.vertical, 36)
                }
            }
            .focusSection()
        }
    }
    #endif

    private var phoneBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 20) {
                        headshot
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bio?.name ?? person.name)
                                .scaledFont(.headlineLarge)
                                .foregroundColor(.textPrimary)
                            lifeLine(label: "Born", value: bio?.birthday, isDate: true)
                            lifeLine(label: "Died", value: bio?.deathday, isDate: true)
                            lifeLine(label: "Birthplace", value: bio?.placeOfBirth, isDate: false)
                            Spacer().frame(height: 10)
                            if !loaded {
                                ProgressView()
                            } else if let text = bio?.biography {
                                Text(text)
                                    .scaledFont(.bodyMedium.subtext())
                                    .foregroundColor(Color.contrastText(.textSecondary))
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("No biography available.")
                                    .scaledFont(.bodyMedium.subtext())
                                    .foregroundColor(Color.contrastText(.textTertiary))
                            }
                            // iOS half of the person TMDB-page surface (the
                            // tvOS half is the corner QR): a tappable link to
                            // the full filmography.
                            #if !os(tvOS)
                            if let personURL = URL(string: "https://www.themoviedb.org/person/\(person.id)") {
                                Link(destination: personURL) {
                                    Label("View on TMDB", systemImage: "arrow.up.right.square")
                                        .scaledFont(.labelMedium)
                                        .foregroundColor(Color.contrastText(.accentPrimary))
                                }
                                .padding(.top, 8)
                            }
                            #endif
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    knownForStrip
                }
                .padding(24)
            }

            HStack(spacing: 16) {
                if let missText {
                    Text(missText)
                        .scaledFont(.labelMedium)
                        .foregroundColor(.statusWarning)
                        .transition(.opacity)
                }
                Spacer()
                Button("Close") { dismiss() }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .task(id: person.id) {
            guard TMDBPosters.isEnabled, let key = TMDBPosters.apiKey else {
                loaded = true
                return
            }
            bio = await TMDBService.personBio(forID: person.id, apiKey: key)
            loaded = true
        }
    }

    private var headshot: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.elevatedBackground.opacity(0.55))
            // w342: the sheet photo renders about 2x the strip card; the
            // w185 thumb would upscale soft on a TV.
            if let url = TMDBService.profileImageURL(path: bio?.profilePath ?? person.profilePath, size: "w342") {
                AuthPosterImage(url: url, placeholder: .clear, maxPixel: 800)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: 48))  // glyph in a fixed box: not text, stays fixed
                    .foregroundColor(Color.contrastText(.textTertiary))
            }
        }
        .frame(width: headshotWidth, height: headshotWidth * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func lifeLine(label: String, value: String?, isDate: Bool) -> some View {
        if let value, !value.isEmpty {
            Text("\(label): \(isDate ? Self.formatBioDate(value) : value)")
                .scaledFont(.bodyMedium.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
                .padding(.top, 4)
        }
    }

    /// TMDB dates arrive as yyyy-MM-dd; show the locale MEDIUM style with
    /// the raw string as the parse-failure fallback.
    private static func formatBioDate(_ raw: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: raw) else { return raw }
        // Format in UTC too: a local-time formatter shifted "1990-06-13"
        // to Jun 12 west of Greenwich (Logan 2026-09-04).
        let out = DateFormatter()
        out.timeZone = TimeZone(identifier: "UTC")
        out.dateStyle = .medium
        out.timeStyle = .none
        return out.string(from: date)
    }

    @ViewBuilder
    private var knownForStrip: some View {
        if let items = bio?.knownFor, !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Known For")
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            knownForTile(item)
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func knownForTile(_ item: TMDBKnownForItem) -> some View {
        Button {
            tapKnownFor(item)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.elevatedBackground.opacity(0.55))
                    if let url = TMDBService.profileImageURL(path: item.posterPath, size: "w185") {
                        AuthPosterImage(url: url, placeholder: .clear, maxPixel: 400)
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .frame(width: tileWidth, height: tileWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text(item.title)
                    .scaledFont(.labelMedium.subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .frame(width: tileWidth, alignment: .leading)
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
    }

    private func tapKnownFor(_ item: TMDBKnownForItem) {
        guard !resolving else { return }
        resolving = true
        Task { @MainActor in
            let found = await resolve(item)
            if !found {
                withAnimation { missText = "Not in your library." }
                try? await Task.sleep(for: .seconds(2))
                withAnimation { missText = nil }
            }
            resolving = false
        }
    }

    #if os(tvOS)
    #endif
}

// MARK: - Known For library deep-link resolution

extension VODStore {
    /// Strip ONE trailing "(YYYY)" and lowercase; keeps a year-only title
    /// intact (mirrors TMDBService.splitTitleYear).
    fileprivate static func normalizeVodTitle(_ raw: String) -> String {
        TMDBService.splitTitleYear(raw).title.lowercased()
    }

    fileprivate func storedTMDBID(of item: VODDisplayItem) -> String? {
        let id = item.movie?.tmdbID ?? item.series?.tmdbID ?? ""
        return id.isEmpty ? nil : id
    }

    /// Resolve a Known For tile to an item in the user's library
    /// (Android parity, dossier Part 1 section 6).
    ///
    /// Matching order: loaded lists (browse + server-search results)
    /// first, with a STRICT tmdb-id match; an entity that carries a
    /// tmdb id can ONLY match by that id (this stops a remake with the
    /// same name hijacking the match), so the normalized-title fallback
    /// applies to id-less rows only. When both miss on a Dispatcharr
    /// source, a one-shot server search runs and the hit is merged into
    /// the browse list BEFORE returning, so the pushed detail screen can
    /// resolve its own item. XC sources load their whole library up
    /// front, making a loaded-list miss a real miss: the server fallback
    /// is skipped there.
    @MainActor
    func resolveKnownForItem(_ kf: TMDBKnownForItem, server: ServerConnection?) async -> VODDisplayItem? {
        let kind: VODItemType = kf.isMovie ? .movie : .series
        let loaded = kf.isMovie ? movieSearchResults : seriesSearchResults
        // Stored catalog first: a strict tmdb-id match, then a normalized
        // title match restricted to rows that carry no id.
        if let hit = await itemsByTMDBID(kind: kind, tmdbIDs: [kf.id])[kf.id] { return hit }
        let wanted = Self.normalizeVodTitle(kf.title)
        if let hit = await itemsByNormalizedTitle(kind: kind, titles: [wanted],
                                                  requireNoTMDBID: true)[wanted] { return hit }
        if let hit = loaded.first(where: { storedTMDBID(of: $0) == kf.id }) { return hit }
        if let hit = loaded.first(where: {
            storedTMDBID(of: $0) == nil && Self.normalizeVodTitle($0.name) == wanted
        }) { return hit }

        guard let server, server.type == .dispatcharrAPI, server.supportsVOD else { return nil }
        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                 auth: .apiKey(server.effectiveApiKey),
                                 userAgent: server.effectiveUserAgent,
                                 authMode: server.dispatcharrHeaderMode)
        let baseURL = server.effectiveBaseURL
        let sID = server.id

        var rows: [VODDisplayItem] = []
        do {
            if kf.isMovie {
                // The query is the tile's exact display title, so the
                // first page is plenty.
                for try await batch in api.searchVODMoviesStream(query: kf.title) {
                    rows = batch.map { makeSearchMovieItem($0, api: api, baseURL: baseURL, serverID: sID) }
                    break
                }
            } else {
                for try await batch in api.searchVODSeriesStream(query: kf.title) {
                    rows = batch.map { makeSearchSeriesItem($0, baseURL: baseURL, serverID: sID) }
                    break
                }
            }
        } catch {
            // Any fetch failure is treated identically to not-in-library.
            return nil
        }

        // Within server results: strict tmdb-id first, then normalized
        // title (no id-blank precondition here).
        let hit = rows.first(where: { storedTMDBID(of: $0) == kf.id })
            ?? rows.first(where: { Self.normalizeVodTitle($0.name) == wanted })
        if let hit { await mergeKnownForHit(hit) }
        return hit
    }
}

// The rest of the media server's pure decisions and words: For You ranking, sorting and merging,
// request states, title page copy, playback steps, holiday collections and name folding.

import Foundation

private func movie(_ key: String, added: Int64 = 0, type: ServerItemType = .movie, show: String? = nil, season: Int? = nil,
                   episode: Int? = nil, offset: Int64 = 0, views: Int = 0, seen: Int64 = 0) -> ServerItem {
    ServerItem(ratingKey: key, type: type, title: key, year: nil, thumb: nil, summary: nil, partKey: nil, season: season,
               episode: episode, viewOffsetMs: offset, viewCount: views, lastViewedAt: seen, addedAt: added, showKey: show)
}

private func seerr(_ id: Int, _ status: SeerrStatus = .unknown) -> SeerrTitle {
    SeerrTitle(tmdbId: id, isMovie: true, title: "T\(id)", year: nil, posterPath: nil, overview: nil, status: status, download: nil)
}

func logicTests() {
    forYouTests()
    titlePageTests()
    requestTests()
    playbackTests()
    setupTests()
    collectionTests()
    nameTests()
    serverMarkTests()
}

/// A watchlist or hidden mark in the shapes the sync writers read (WatchlistEntry, CloudHiddenEntry).
private struct Mark: Equatable {
    let vodID: String
    let serverID: String?
}

// Titles only the media server has never leave this device in iCloud, cloud snapshot or Dispatcharr
// Sync rows (apps without the feature would show a blank tile), and a list from another device never
// removes them here. Android ServerKeys.isServerMark; the sync writers are held to these by
// server_marks_guard.py.
private func serverMarkTests() {
    let playlist = "6B1C9D2E-0000-4000-8000-000000000001"
    let standIn = ServerOnlyMarks.standInServerID
    eq(standIn, "00000000-0000-0000-0000-00000000F1E7", "the stand-in serverID is the one the screens use")
    check(ServerOnlyMarks.isServerMark(vodID: "plexlib:123", serverID: standIn), "a library tile for a server title")
    check(ServerOnlyMarks.isServerMark(vodID: "plex:9", serverID: standIn), "a Continue Watching stand-in")
    check(ServerOnlyMarks.isServerMark(vodID: "77", serverID: standIn.lowercased()), "the stand-in serverID in any case")
    check(ServerOnlyMarks.isServerMark(vodID: "plexlib:123", serverID: nil), "a server id without a playlist")
    check(ServerOnlyMarks.isServerMark(vodID: "plex:9", serverID: playlist), "a server id filed under a playlist")
    check(!ServerOnlyMarks.isServerMark(vodID: "123", serverID: playlist), "a playlist title is shared")
    check(!ServerOnlyMarks.isServerMark(vodID: "123", serverID: nil), "an old unscoped playlist row is shared")
    check(!ServerOnlyMarks.isServerMark(vodID: "plexy", serverID: playlist), "only the exact prefixes count")

    // Watchlist rows and tombstones ("serverID|vodID").
    let rows = [Mark(vodID: "1", serverID: playlist), Mark(vodID: "plexlib:5", serverID: standIn),
                Mark(vodID: "plex:6", serverID: standIn), Mark(vodID: "2", serverID: nil)]
    eq(ServerOnlyMarks.shareable(rows, vodID: { $0.vodID }, serverID: { $0.serverID }),
       [Mark(vodID: "1", serverID: playlist), Mark(vodID: "2", serverID: nil)], "uploads leave out server-only watchlist rows")
    check(ServerOnlyMarks.shareable([Mark](), vodID: { $0.vodID }, serverID: { $0.serverID }).isEmpty, "nothing to share")
    check(ServerOnlyMarks.isServerWatchKey("\(standIn)|plexlib:5"), "a server title's tombstone stays here")
    check(ServerOnlyMarks.isServerWatchKey("|plex:6"), "an unscoped server tombstone stays here")
    check(!ServerOnlyMarks.isServerWatchKey("\(playlist)|1"), "a playlist tombstone is shared")
    check(!ServerOnlyMarks.isServerWatchKey("no separator"), "a key not in the tombstone shape is left as it was")

    // Hidden titles (serverID -> "movie|<id>" -> entry).
    check(ServerOnlyMarks.isServerHiddenKey("movie|plexlib:5", serverID: playlist), "a hidden server title")
    check(ServerOnlyMarks.isServerHiddenKey("series|7", serverID: standIn), "anything in the stand-in's bucket")
    check(ServerOnlyMarks.isServerHiddenKey("plex:8", serverID: playlist), "a bare id")
    check(!ServerOnlyMarks.isServerHiddenKey("movie|7", serverID: playlist), "a hidden playlist title is shared")
    let local: [String: [String: Int]] = [
        playlist: ["movie|1": 10, "series|plexlib:2": 11],
        standIn: ["movie|plexlib:3": 12],
    ]
    eq(ServerOnlyMarks.shareableHidden(local), [playlist: ["movie|1": 10]], "uploads leave out server-only hidden titles")
    eq(ServerOnlyMarks.shareableHidden([standIn: ["movie|plex:3": 1]]), [:], "a table of only server titles shares nothing")

    // An older device's list replaces this one's: its playlist titles win, server-only ones stay.
    let remote: [String: [String: Int]] = [playlist: ["movie|4": 20, "movie|plexlib:9": 21], "OTHER": ["series|5": 22]]
    eq(ServerOnlyMarks.replacingHidden(local: local, remote: remote),
       [playlist: ["movie|4": 20, "series|plexlib:2": 11], standIn: ["movie|plexlib:3": 12], "OTHER": ["series|5": 22]],
       "a remote replace keeps this device's server-only hidden titles and takes none from the remote")
    eq(ServerOnlyMarks.replacingHidden(local: local, remote: [:]),
       [playlist: ["series|plexlib:2": 11], standIn: ["movie|plexlib:3": 12]], "an empty remote clears only playlist titles")
    eq(ServerOnlyMarks.replacingHidden(local: [playlist: ["series|plexlib:2": 11]], remote: [playlist: ["series|plexlib:2": 99]]),
       [playlist: ["series|plexlib:2": 11]], "this device's server-only entry wins over a remote copy")
}

private func forYouTests() {
    // Badges.
    eq(BadgeKind.of("Requested"), .requested, "badge: requested")
    eq(BadgeKind.of("Downloading"), .downloading, "badge: downloading")
    eq(BadgeKind.of("Ready"), .available, "badge: ready")
    eq(BadgeKind.of("Partly Available"), .available, "badge: available suffix")
    eq(BadgeKind.of("On Plex"), .available, "badge: on Plex")
    eq(BadgeKind.of("Coming soon"), .other, "badge: anything else")

    // Studios and networks.
    eq(Brand.of(movies: true).count, 12, "twelve studios")
    eq(Brand.of(movies: false).count, 16, "sixteen networks")
    check(Brand.studios.allSatisfy(\.isStudio) && !Brand.networks.contains(where: \.isStudio), "studio and network kinds")
    eq(Brand.named("pixar", movies: true)?.id, 3, "studio by name, any case")
    eq(Brand.named("Pixar ", movies: true)?.label, "Pixar", "studio name trimmed")
    eq(Brand.named("Nobody", movies: false), nil, "no such network")
    eq(Set(Brand.studios.map(\.id)).count, Brand.studios.count, "studio ids are unique")
    eq(Set(Brand.networks.map(\.id)).count, Brand.networks.count, "network ids are unique")
    eq(Brand.networks.first?.id, 213, "Netflix leads the networks")

    // Recent arrivals.
    let now: Int64 = 10_000_000
    let arrivals = RecentArrivals.of([
        movie("e1", added: now - 10, type: .episode, show: "showA", season: 1, episode: 3),
        movie("e2", added: now - 20, type: .episode, show: "showB", season: 1, episode: 1),
        movie("e3", added: now - 30, type: .episode, show: nil, season: 1, episode: 1),
        movie("m1", added: now - 40),
        movie("m2", added: now - 50),
        movie("m3", added: now - 30 * 24 * 3600 - 1),
    ], nowSec: now, max: 3)
    eq(arrivals.map(\.ratingKey), ["showA", "showB", "m1"], "arrivals: capped, an episode without a show skipped, old left out")
    eq(arrivals.map(\.label), ["New Episodes", "New", "New"], "arrivals: a new show, more episodes")
    eq(RecentArrivals.of([], nowSec: now, max: 5), [], "no arrivals")

    // Suggestions: titles named by more lists rank higher, then the earlier named.
    let ranked = Suggestions.rank([[seerr(1), seerr(2), seerr(3)], [seerr(3), seerr(4, .blocklisted), seerr(5)], [seerr(9)]],
                                  owned: [2], max: 10)
    eq(ranked.map(\.tmdbId), [3, 1, 9, 5], "rank: shared first, owned and blocked left out")
    eq(Suggestions.rank([[seerr(1), seerr(2)], [seerr(3)]], owned: [], max: 2).map(\.tmdbId), [1, 3], "rank: one place at a time, capped")
    eq(Suggestions.rank([], owned: [], max: 3), [], "rank: nothing")
    eq(Suggestions.alternate([1], [2, 3, 4]), [1, 2, 3, 4], "alternate: a longer second list")

    // Merging request server titles into a sorted library list.
    let order = MergedOrder(libraryCount: 3, finalAt: [0, 2, 5])
    eq(order.count, 6, "merged size")
    eq((0..<6).map { order.place($0) }, [.other(0), .library(0), .other(1), .library(1), .library(2), .other(2)], "merged places")
    eq(Suggestions.mergePlaces(libraryCount: 0, othersCount: 2) { _, _ in 0 }.finalAt, [0, 1], "merge into nothing")
    eq(Suggestions.mergePlaces(libraryCount: 3, othersCount: 0) { _, _ in 0 }.count, 3, "merge nothing in")

    // Sorting a grid of playlist and request server titles together.
    func f(_ k: String, year: Int? = nil, rating: Double? = nil, added: Double? = nil) -> MediaSortFacts {
        MediaSortFacts(sortKey: k, year: year, rating: rating, addedAt: added)
    }
    check(MediaSortFacts.compare(f("b", added: 5), f("a", added: 9), sortRaw: "recentlyAdded") > 0, "recently added: newest first")
    check(MediaSortFacts.compare(f("b", added: 5), f("a"), sortRaw: "recentlyAdded") < 0, "recently added: unknown last")
    check(MediaSortFacts.compare(f("a"), f("b", added: 1), sortRaw: "recentlyAdded") > 0, "recently added: unknown last, other side")
    check(MediaSortFacts.compare(f("a"), f("b"), sortRaw: "recentlyAdded") < 0, "recently added: both unknown, by title")
    check(MediaSortFacts.compare(f("a", rating: 5), f("b", rating: 9), sortRaw: "ratingHigh") > 0, "rating: highest first")
    check(MediaSortFacts.compare(f("a", rating: 5), f("b", rating: 5), sortRaw: "ratingHigh") < 0, "rating: a tie by title")
    check(MediaSortFacts.compare(f("a", year: 2000), f("b", year: 2000), sortRaw: "yearNewest") < 0, "year: a tie by title")
    check(MediaSortFacts.compare(f("Zed"), f("apple"), sortRaw: "titleAZ") < 0, "keys compare as bytes, capitals first")
    check(MediaSortFacts.compare(f("b"), f("a"), sortRaw: "somethingNew") > 0, "an unknown sort is by title")
    eq(MediaSortFacts.compare(f("a"), f("a"), sortRaw: "titleZA"), 0, "same key")
    check(MediaSortFacts.compare(f("a", year: nil), f("b", year: 1999), sortRaw: "yearOldest") > 0, "oldest: unknown year last")
    eq(RequestableResults.kept(owned: [("heat", 1995)], found: []), [], "requestable: nothing found")
    eq(RequestableResults.kept(owned: [("heat", nil)], found: [("heat", 1995), ("heat", nil)]), [0], "requestable: an owned title with no year")

    // Browse words and tints.
    eq(BrowseCopy.pickChip("Disney", count: 48), "Disney  48", "pick chip with a count")
    eq(BrowseCopy.pickChip("Disney", count: nil), "Disney", "pick chip while counting")
    eq([BrowseCopy.browseBy, BrowseCopy.thisSeason, BrowseCopy.clear, BrowseCopy.collections],
       ["Browse by", "This season", "Clear, show the whole library", "Collections"], "browse words")
    eq(BrowseTileHue.hues.count, 8, "eight tints")
    eq(BrowseTileHue.seasonTag, 0xFFC24D, "season tag amber")
    eq(BrowseTileHue.index(""), 0, "an empty name takes the first tint")
    check((0..<200).allSatisfy { (0..<8).contains(BrowseTileHue.index("name \($0) with a long tail to overflow the hash")) }, "every tint index is in range")
    eq(BrowseArtParse.logoBase, "https://image.tmdb.org/t/p/w300", "logo base")
    eq(BrowseArtParse.logoURL(Data(#"{"logo_path":"no-slash.png"}"#.utf8)), nil, "a logo path must start with a slash")
    eq(BrowseArtParse.keywordID(Data(#"{"results":[{"name":"christmas"}]}"#.utf8), name: "christmas"), nil, "a keyword with no id")
    eq(BrowseArtParse.backdropURL(Data(#"{"results":[{"backdrop_path":"x.jpg"},{"backdrop_path":"/y.jpg"}]}"#.utf8)),
       "https://image.tmdb.org/t/p/w780/y.jpg", "a backdrop path must start with a slash")
    eq(BrowseArtParse.backdropURL(Data("oops".utf8)), nil, "backdrop: not JSON")
}

private func titlePageTests() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    eq(DetailCopy.timeLeft(positionMs: 60_000, durationMs: 60_000 * 61), "1h 0m left", "time left: an exact hour")
    eq(DetailCopy.timeLeft(positionMs: 59_999, durationMs: 60_000), "1 min left", "time left: under a minute rounds up")
    check(DetailCopy.timeLeft(positionMs: 60_000, durationMs: 60_000) == nil, "time left: finished")
    eq(DetailCopy.withTimeLeft("Play", positionMs: 0, durationMs: 10), "Play", "no time left to add")
    eq(DetailCopy.sourceBadge(onServer: true, inPlaylist: true, partly: true), "Plex + Playlist", "partly, but in the playlist")
    eq(DetailCopy.sourceBadge(onServer: true, inPlaylist: false), "On Plex", "page badge: Plex only")
    check(DetailCopy.requestHint.hasPrefix("Your Plex server will get it."), "request hint")
    eq(DetailCopy.request, "Request", "request word")
    eq(DetailCopy.progress(positionMs: 200, durationMs: 100), 1, "progress caps at the end")
    check(DetailCopy.progress(positionMs: 5, durationMs: 0) == nil, "progress: no length")
    check(DetailCopy.statusBadge(.notInLibraryYet) == nil && DetailCopy.statusBadge(.play(canRequestMore: true)) == nil, "status badge: none")
    eq(DetailCopy.statusCard(.downloading(percent: 5, finishesAt: nil), now: now), DetailStatus(title: "Downloading to Plex", percent: 5, detail: nil),
       "status card: downloading, no time")
    eq(DetailCopy.statusCard(.downloading(percent: 5, finishesAt: now.addingTimeInterval(30)), now: now)?.detail, "Under 1 min left", "status card: capitalized")
    eq(DetailCopy.statusCard(.notInLibraryYet, now: now)?.detail, "It shows up here once Plex has read it in", "status card: ready detail")
    check(DetailCopy.statusCard(.unavailable, now: now) == nil, "status card: unavailable")
    check(DetailCopy.statusLabel(.play(canRequestMore: false), now: now) == nil, "status label: playable")
    eq(DetailCopy.statusLabel(.request, now: now), "Nothing Left to Request", "status label: request")
    eq(DetailCopy.statusLabel(.requested, now: now), "Requested", "status label: requested")
    eq(DetailCopy.statusLabel(.downloading(percent: 9, finishesAt: nil), now: now), "Downloading 9%", "status label: downloading")
    eq(DetailLayout.phone([Int]()).round, [], "phone: no actions")
    eq(DetailLayout.phone([1, 2, 3]).more, [], "phone: nothing in More")
    eq(DetailLayout.tv([1, 2, 3], inRow: { $0 == 2 }).more, [1, 3], "tv: the rest in More")
    eq(DetailLayout.phoneSlots, 4, "four round buttons")

    eq(TitleActions.of(playable: false, status: .partiallyAvailable, download: nil), .request, "partly there, not playable here: request")
    eq(TitleActions.of(playable: false, status: .deleted, download: nil), .request, "deleted: request again")
    eq(TitleActions.of(playable: true, status: .blocklisted, download: nil), .play(canRequestMore: false), "playable wins over blocked")
    eq(DiscoverBadge.of(status: .blocklisted, download: nil), nil, "blocked: no badge")
    eq(DiscoverBadge.of(status: .deleted, download: nil), nil, "deleted: no badge")
    eq(SourceBadge.of(onPlex: false, inPlaylist: false), nil, "neither: no badge")
    eq([SourceBadge.plex, SourceBadge.partPlex, SourceBadge.playlist, SourceBadge.both],
       ["On Plex", "Partly on Plex", "In Playlist", "Plex + Playlist"], "badge words")

    // Marks from Plex beside this device's own.
    let local = WatchMark(positionMs: 0, durationMs: 0, isFinished: false, updatedMs: 1_000)
    let watched = ServerMarks.merge(local: nil, server: .init(positionMs: 0, durationMs: 0, viewCount: 2, seenSec: 0))
    eq(watched, WatchMark(positionMs: 0, durationMs: 0, isFinished: true, updatedMs: 0), "watched in Plex with no length or time")
    eq(ServerMarks.merge(local: local, server: .init(positionMs: 0, durationMs: 0, viewCount: 1, seenSec: 1)), local, "this device is newer")
    let partWay = ServerMarks.merge(local: local, server: .init(positionMs: 30_000, durationMs: 0, viewCount: 0, seenSec: 5))
    eq(partWay, WatchMark(positionMs: 30_000, durationMs: 0, isFinished: false, updatedMs: 5_000), "part way, no length on either side")
    let rewatch = ServerMarks.Server(positionMs: 10, durationMs: 100, viewCount: 1, seenSec: 1)
    check(!rewatch.watched && rewatch.partWay, "part way through a second viewing is part way")
    let finishedHere = WatchMark(positionMs: 3_600_000, durationMs: 3_600_000, isFinished: true, updatedMs: 1_000)
    eq(ServerMarks.merge(local: finishedHere, server: .init(positionMs: 600_000, durationMs: 3_610_000, viewCount: 0, seenSec: 5))?.isFinished, false,
       "a later part way in Plex reopens a finished title")
    eq(ServerMarks.merge(local: nil, server: nil), nil, "nothing anywhere")

    // Next episode lines in the person's calendar.
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let dec15 = Date(timeIntervalSince1970: 1_765_800_000) // 2025-12-15 12:00 UTC
    func nextEp(_ y: Int, _ m: Int, _ d: Int) -> SeerrNextEpisode { .init(season: 1, episode: 2, airDate: DayStamp(year: y, month: m, day: d)) }
    eq(NextEpisodeText.of(nextEp(2025, 12, 15), now: dec15, calendar: cal), "Next episode (S1 E2) today", "next episode text: today")
    eq(NextEpisodeText.of(nextEp(2025, 12, 16), now: dec15, calendar: cal), "Next episode (S1 E2) tomorrow", "next episode text: tomorrow")
    let later = NextEpisodeText.of(nextEp(2026, 1, 9), now: dec15, calendar: cal) ?? ""
    check(later.hasPrefix("Next episode (S1 E2) on ") && later.contains("2026") && later.count > "Next episode (S1 E2) on ".count,
          "next episode text: a date (\(later))")
    check(NextEpisodeText.of(nextEp(2025, 12, 14), now: dec15, calendar: cal) == nil, "next episode text: past")
    check(NextEpisodeText.of(nil) == nil, "next episode text: unknown")
    check(NextEpisodeText.of(nextEp(9999, 12, 31)) != nil, "next episode text: far ahead, today's calendar")
}

private func requestTests() {
    func open(_ id: Int, _ s: RequestState, movie: Bool = true) -> OpenRequest {
        OpenRequest(title: RequestedTitle(tmdbId: id, isMovie: movie, title: "T\(id)"), state: s)
    }
    // Words on a request's row, and after sending one.
    let now = Date(timeIntervalSince1970: 0)
    let words: [(RequestState, String)] = [(.awaitingApproval, "Waiting for approval"), (.searching, "Searching"),
                                           (.notOnServerYet, "Not in Plex yet"), (.ready, "Ready"), (.declined, "Declined"), (.failed, "Failed")]
    for (state, text) in words { eq(MSRequestCopy.label(open(1, state), now: now), text, "request row: \(state)") }
    var downloading = open(1, .downloading)
    eq(MSRequestCopy.label(downloading, now: now), "Downloading 0%", "request row: downloading, nothing known")
    downloading.percent = 40
    downloading.finishesAt = now.addingTimeInterval(600)
    eq(MSRequestCopy.label(downloading, now: now), "Downloading 40%, about 10 min left", "request row: downloading")
    check(MSRequestCopy.label(open(1, .searching)) == "Searching", "request row with today's time")
    let results: [(SeerrRequestResult, String)] = [(.sent, "Request sent."), (.alreadyRequested, "Already requested."),
                                                   (.notAllowed, "This account is not allowed to request that."),
                                                   (.signedOut, "Signed out of the request server. Connect it again in Settings."),
                                                   (.failed, "The request could not be sent. Try again.")]
    for (r, text) in results { eq(MSRequestCopy.result(r), text, "after a request: \(r)") }

    // States.
    eq(RequestRules.state(requestStatus: 2, media: .unknown, downloading: true, onServer: false), .downloading, "downloading before it arrives")
    eq(RequestRules.state(requestStatus: 3, media: .available, downloading: false, onServer: true), .declined, "declined wins")
    eq(RequestRules.state(requestStatus: 5, media: .unknown, downloading: false, onServer: false), .notOnServerYet, "completed, not in Plex")
    check(RequestRules.isWaiting(.searching) && RequestRules.isWaiting(.notOnServerYet) && !RequestRules.isWaiting(.ready)
          && !RequestRules.isWaiting(.declined) && !RequestRules.isWaiting(.failed), "waiting states")
    eq(RequestedTitle(tmdbId: 3, isMovie: false, title: "S").key, "tv:3", "a show's key")
    eq(RequestState(rawValue: "notOnServerYet"), .notOnServerYet, "stored state names")

    // The ready row stays short.
    var board = ReadyBoard(waiting: Set((1...25).map { "movie:\($0)" }))
    let all = (1...25).map { open($0, .ready) }
    let upd = RequestRules.update(board: board, requests: all, playedAtMs: [:], nowMs: 10)
    eq(upd.newlyReady.count, 25, "every waited title is announced")
    eq(upd.board.ready.count, 20, "the ready row holds twenty")
    check(upd.board.waiting.isEmpty, "nothing still waited for")
    // A dismissed title asked for again is waited for again.
    board = RequestRules.dismiss(ReadyBoard(), key: "movie:1")
    board = RequestRules.update(board: board, requests: [open(1, .searching)], playedAtMs: [:], nowMs: 1).board
    check(board.dismissed.isEmpty && board.waiting == ["movie:1"], "asked again: no longer dismissed")
    eq(RequestRules.update(board: board, requests: [open(1, .ready)], playedAtMs: [:], nowMs: 2).newlyReady.map(\.tmdbId), [1], "and announced when it arrives")
    // Dismissing twice keeps one entry; the list is capped.
    var many = ReadyBoard()
    for i in 0..<205 { many = RequestRules.dismiss(many, key: "movie:\(i)") }
    many = RequestRules.dismiss(many, key: "movie:204")
    eq(many.dismissed.count, 200, "dismissed list capped")
    eq(many.dismissed.last, "movie:204", "dismissed again moves to the end")
    eq(RequestRules.visibleOpen([], dismissed: []), [], "no requests")
    let board2 = ReadyBoard(waiting: ["tv:5"], ready: [], dismissed: [], notOnServerChecks: ["tv:5": 3])
    let roundTrip = try? JSONDecoder().decode(ReadyBoard.self, from: JSONEncoder().encode(board2))
    eq(roundTrip, board2, "the board round trips")
    check(ServerTiles.wanted(serverConnected: true, hasViews: true, catalog: "a"), "a server's own titles are asked for")
    check(!ServerTiles.wanted(serverConnected: false, hasViews: true, catalog: "a") && !ServerTiles.wanted(serverConnected: true, hasViews: false, catalog: "a"), "not without a server or its views")
    check(!ServerTiles.wanted(serverConnected: true, hasViews: true, catalog: nil), "nor before the playlist's catalog is known")
    check(ServerTiles.join(filtered: false, listed: "a", catalog: "a"), "they join the current list")
    check(!ServerTiles.join(filtered: false, listed: nil, catalog: nil) && !ServerTiles.join(filtered: false, listed: "a", catalog: "b"), "not one still being built")
    check(!ServerTiles.join(filtered: true, listed: "a", catalog: "a"), "nor a filtered one")
    eq(RequestPolling.maxNotOnServerChecks, 20, "checks before leaving a title alone")
    eq(RequestPolling.count(["movie:1": 4], requests: [open(1, .notOnServerYet), open(1, .notOnServerYet)]), ["movie:1": 5], "one count per check, not per request")
}

private func playbackTests() {
    // A connection that never played yet has longer to settle.
    var w = StallWatch()
    _ = w.tick(nowMs: 0, buffering: true, wantsToPlay: true)
    check(!w.tick(nowMs: 20_000, buffering: true, wantsToPlay: true), "starting up: 20 s is not too long")
    check(w.tick(nowMs: 25_000, buffering: true, wantsToPlay: true), "starting up: 25 s is too long")
    check(!w.tick(nowMs: 26_000, buffering: true, wantsToPlay: true), "after a drop it settles again")
    var started = StallWatch()
    started.reset(nowMs: 0, started: true)
    check(!started.tick(nowMs: 9_000, buffering: true, wantsToPlay: true), "a started stream after a seek")
    check(!started.tick(nowMs: 20_000, buffering: true, wantsToPlay: true), "11 s past the settling time is not yet too long")
    check(started.tick(nowMs: 21_000, buffering: true, wantsToPlay: true), "12 s past the settling time")
    var paused = StallWatch()
    check(!paused.tick(nowMs: 0, buffering: false, wantsToPlay: false), "paused and loaded")
    check(!paused.tick(nowMs: 1_000, buffering: true, wantsToPlay: true), "never played: a stall is not counted yet")
    eq(Quality.all.map(\.maxKbps), [nil, 8_000, 4_000, 1_500], "quality steps")
    eq(Quality.below(Quality.all[1]), Quality.all[2], "high to medium")
    eq(Quality.below(Quality(maxKbps: 123, label: "Odd")), nil, "a quality not on the list")
    eq(Quality.original.id, "Original", "a quality's id is its label")
    let intro = IntroMarker(startMs: 5_000, endMs: 65_000)
    check(!intro.covers(4_999) && intro.covers(5_000) && intro.covers(63_999) && !intro.covers(64_000), "intro covers until a second before its end")

    eq(PlexPlayback.fixFor(cannotPlayHere: false, httpStatus: 403, route: nil, alreadyTranscoding: false),
       .explain("Plex would not play this title. Check that this account can watch it on this server."), "a refusal with no route")
    if case .explain(let why)? = PlexPlayback.fixFor(cannotPlayHere: true, httpStatus: 401, route: .relay, alreadyTranscoding: false) {
        check(why.contains("Remote Watch Pass"), "a refusal over the relay")
    } else { check(false, "a 401 over the relay is explained") }
    check(PlexPlayback.fixFor(cannotPlayHere: true, httpStatus: 500, route: .local, alreadyTranscoding: false) == .useTranscode, "a server error with a decode failure")
    func ep(_ s: Int?, _ e: Int?, views: Int = 0, offset: Int64 = 0, seen: Int64 = 0) -> ServerItem {
        movie("s\(s ?? 0)e\(e ?? 0)", type: .episode, season: s, episode: e, offset: offset, views: views, seen: seen)
    }
    eq(PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2, views: 2, offset: 900)])?.item.ratingKey, "s1e1", "a rewatch in progress is not resumed")
    eq(PlexNextEpisode.pick([ep(nil, nil), ep(1, 1)])?.item.ratingKey, "s0e0", "episodes with no numbers come first")
    eq(PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2), ep(1, 3, views: 1)])?.item.ratingKey, "s1e2", "after the last watched there is none left: the first unwatched")
    eq(PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2), ep(1, 3, views: 1)])?.resuming, false, "not resuming")

    eq(PlexAccess.routeLabel(.local), "Home network", "route label: home")
    eq(PlexAccess.routeLabel(.remote), "Over the internet", "route label: internet")
    eq(PlexAccess.routeLabel(.relay), "Plex relay (lower quality)", "route label: relay")
    check(PlexAccess.awayFromHomeNote(serverHasPass: false, accountHasPass: true).contains("your Plex subscription"), "note: the account's pass")
    eq(PlexAccess.route(PlexConnection(uri: "x", local: false, relay: false)), .remote, "remote route")
    eq(PlexAccess.route(PlexConnection(uri: "x", local: true, relay: true)), .relay, "a relay on the home network is still the relay")
    let same = [PlexConnection(uri: "http://a", local: true, relay: false), PlexConnection(uri: "http://b", local: true, relay: false)]
    eq(PlexAccess.preferred(same), same, "equal addresses keep their order")
    eq(PlexAccess.preferred([]), [], "no addresses")
    let watch = [PlexWatch(discoverKey: "a", isMovie: true, title: "Heat", year: nil, tmdbId: nil),
                 PlexWatch(discoverKey: "b", isMovie: true, title: "Heat", year: 1995, tmdbId: "949")]
    eq(PlexWatchMatch.pick(watch, title: "heat!", year: 1995, isMovie: true, tmdbId: nil)?.discoverKey, "a", "a catalog entry with no year matches by name")
    eq(PlexWatchMatch.pick(watch, title: "Heat", year: nil, isMovie: true, tmdbId: "1")?.discoverKey, "a", "an id that matches nothing falls back to the name")
    eq(PlexWatchMatch.pick([], title: "Heat", year: nil, isMovie: true, tmdbId: nil), nil, "nothing to pick from")

    eq(WatchRules.serverResume(serverOffsetMs: 5000, serverSeenSec: 0, localUpdatedMs: 0), nil, "a server position with no time is not newer")
    check(WatchRules.sameLength(playingMs: 1_000_000, serverMs: 1_100_000), "two minutes of slack on a short title")
    check(WatchRules.sameLength(playingMs: 10_000_000, serverMs: 10_450_000), "five percent on a long title")
    check(!WatchRules.sameLength(playingMs: 10_000_000, serverMs: 10_600_000), "past five percent")
    check(!WatchRules.isWatched(positionMs: -5, durationMs: -10), "a negative length is not watched")

    var hidden: [String: Int64] = [:], order: [String] = []
    (hidden, order) = ContinueHide.hide(hidden, order: order, key: "m:1", lastViewedAt: 5)
    (hidden, order) = ContinueHide.hide(hidden, order: order, key: "m:2", lastViewedAt: 6)
    (hidden, order) = ContinueHide.hide(hidden, order: order, key: "m:1", lastViewedAt: 7)
    eq(order, ["m:2", "m:1"], "hiding again moves it to the end")
    eq(hidden["m:1"], 7, "hiding again keeps the newer time")
    eq(ContinueHide.movieKey("5"), "m:5", "movie key")

    let r = PendingReports.Report(serverId: "s", ratingKey: "k", positionMs: 1, durationMs: 2, watched: true, atMs: 3)
    eq(PendingReports.without([r], serverId: "s", ratingKey: "k"), [], "a report taken out")
    eq(PendingReports.without([r], serverId: "other", ratingKey: "k"), [r], "another server's report stays")
    eq(PendingReports.add([r], .init(serverId: "t", ratingKey: "k", positionMs: 5, durationMs: 6, watched: nil, atMs: 7)).count, 2,
       "the same title on another server is another report")
    eq(PendingReports.encode([]), "[]", "no reports")
    eq(PendingReports.decode(nil), [], "nothing stored")
    eq(PendingReports.decode(PendingReports.encode([r])).first?.watched, true, "a watched mark survives")

    eq(DownloadEta.parseTimeLeft("  00:00:59  "), 59, "time left with spaces")
    eq(DownloadEta.parseTimeLeft(""), nil, "time left: empty")
    eq(DownloadEta.parseTimeLeft("1:2"), nil, "time left: too short")
    let t0 = Date(timeIntervalSince1970: 0)
    eq(DownloadEta.left(finishesAt: t0.addingTimeInterval(59), now: t0), "under 1 min left", "59 s")
    eq(DownloadEta.left(finishesAt: t0.addingTimeInterval(61), now: t0), "about 2 min left", "61 s rounds up")
    eq(DownloadEta.left(finishesAt: t0.addingTimeInterval(86_399), now: t0), "about 24 h left", "just under a day")
    eq(DownloadEta.left(finishesAt: t0, now: t0), nil, "finishing now")
}

private func setupTests() {
    eq(MediaSetupRules.seerrPort, 5055, "Seerr's port")
    eq(MediaSetupRules.onSeerrPort(nil), nil, "no address")
    eq(MediaSetupRules.onSeerrPort("not a url at all"), nil, "not an address")
    eq(MediaSetupRules.onSeerrPort("https://a-b-c-d.hash.plex.direct:32400"), nil, "a plex.direct name that is not an address")
    eq(MediaSetupRules.onSeerrPort("https://8-8-8-8.hash.plex.direct:32400"), nil, "a plex.direct name with an internet address")
    eq(MediaSetupRules.onSeerrPort("http://localhost:32400"), "http://localhost:5055", "localhost")
    eq(MediaSetupRules.candidates(synced: "http://example.com", plexConnections: [], dispatcharrURL: "http://192.168.1.5:9191"),
       ["http://192.168.1.5:5055"], "a synced address that needs https is skipped")
    eq(MediaSetupRules.candidates(synced: "http://192.168.1.5:5055", plexConnections: [PlexConnection(uri: "http://192.168.1.5:32400", local: true, relay: false)],
                                  dispatcharrURL: "http://192.168.1.5"), ["http://192.168.1.5:5055"], "the same address once")
    check(!MediaSetupRules.asksSameAccount(adultProfiles: 0), "no adults")
    eq(MediaSetupCopy.serverLine(.plex, "Basement"), "Plex: Basement", "done: Plex line")
    eq(MediaSetupCopy.foundLine("http://192.168.1.5:5055"), "Request server found at http://192.168.1.5:5055", "found line")
    eq(MediaSetupCopy.finishTitle(server: ""), "Your home uses Plex. Sign in to finish.", "an empty server name")
    let words = [MediaSetupCopy.title, MediaSetupCopy.body, MediaSetupCopy.signIn, MediaSetupCopy.skip, MediaSetupCopy.laterHint,
                 MediaSetupCopy.codeLead, MediaSetupCopy.codeLeadQr, MediaSetupCopy.waiting, MediaSetupCopy.cancel, MediaSetupCopy.pickServer,
                 MediaSetupCopy.doneTitle, MediaSetupCopy.looking, MediaSetupCopy.useIt, MediaSetupCopy.notNow, MediaSetupCopy.addressLabel,
                 MediaSetupCopy.connect, MediaSetupCopy.notFoundTV, MediaSetupCopy.notFoundPhone, MediaSetupCopy.sameAccountQuestion(others: false), MediaSetupCopy.sameAccountQuestion(others: true),
                 MediaSetupCopy.signInAlso(.emby), MediaSetupCopy.requestsOn(.emby), MediaSetupCopy.password(.emby), MediaSetupCopy.passwordNote(.emby),
                 MediaSetupCopy.sameAccount, MediaSetupCopy.ownAccounts, MediaSetupCopy.done, MediaSetupCopy.tryAgain, MediaSetupCopy.connecting]
    check(words.allSatisfy { !$0.isEmpty && !$0.contains("  ") }, "setup words are all there")
    eq(MediaSetupCopy.signIn, "Sign In to Plex", "the same sign-in words as Android")
    check(MediaSetupCopy.codeLead.contains("plex.tv/link"), "the code page names plex.tv/link")

    // Addresses the person types for the request server.
    eq(SeerrAddress.parse("http://localhost:5055"), .ok("http://localhost:5055"), "localhost")
    eq(SeerrAddress.parse("http://nas.local:5055//"), .ok("http://nas.local:5055"), "a .local name, slashes trimmed")
    eq(SeerrAddress.parse("http://127.0.0.1:5055"), .ok("http://127.0.0.1:5055"), "loopback")
    eq(SeerrAddress.parse("http://172.16.0.1"), .ok("http://172.16.0.1"), "172.16 is private")
    eq(SeerrAddress.parse("http://172.31.255.255"), .ok("http://172.31.255.255"), "172.31 is private")
    eq(SeerrAddress.parse("http://100.128.0.1"), .needsHTTPS, "100.128 is public")
    eq(SeerrAddress.parse("http://256.1.1.1"), .needsHTTPS, "not an address: a public name")
    eq(SeerrAddress.parse("http://my.nas"), .needsHTTPS, "a dotted name is public")
    eq(SeerrAddress.parse("HTTPS://Requests.Example.com"), .ok("HTTPS://Requests.Example.com"), "capitals kept as typed")
    eq(SeerrAddress.parse("https://example.com/#x"), .invalid, "a fragment")
    eq(SeerrAddress.parse("https://example.com/seerr"), .ok("https://example.com/seerr"), "a path is kept")
    eq(SeerrReach.downSeconds, 60, "a minute before trying home again")
    check(SeerrReach().worthTrying(), "a new reach record with the real clock")
}

private func collectionTests() {
    // Holiday collections.
    eq(SeasonalCollection.allCases.map(\.id), ["christmas", "halloween", "thanksgiving", "valentines", "easter"], "collections")
    eq(SeasonalCollection.ordered(month: 12).first, .christmas, "December: Christmas first")
    eq(SeasonalCollection.ordered(month: 11).prefix(2), [.christmas, .thanksgiving], "November: both in season, in order")
    eq(SeasonalCollection.ordered(month: 10).first, .halloween, "October: Halloween first")
    eq(SeasonalCollection.ordered(month: 2).first, .valentines, "February: Valentine's first")
    eq(SeasonalCollection.ordered(month: 4).first, .easter, "April: Easter first")
    eq(SeasonalCollection.ordered(month: 7), SeasonalCollection.allCases, "July: the usual order")
    eq(SeasonalCollection.ordered().count, 5, "today's order has every collection")
    for c in SeasonalCollection.allCases {
        check(!c.label.isEmpty && !c.emoji.isEmpty && !c.months.isEmpty, "\(c): label, emoji, months")
        check(!c.titleWords.isEmpty && !c.categoryWords.isEmpty && !c.tmdbKeywords.isEmpty && !c.strongWords.isEmpty, "\(c): words")
        check(c.months.allSatisfy { (1...12).contains($0) }, "\(c): months are months")
        check(Set(c.strongWords).isSubset(of: Set(c.titleWords)), "\(c): strong words are title words")
        check(SeasonalCollection.wordRegex(c.titleWords) != nil, "\(c): its words make a pattern")
    }
    eq(SeasonalCollection.valentines.label, "Valentine's", "Valentine's label")
    eq(SeasonalCollection.easter.tmdbKeywords.first, "easter", "Easter's keyword")
    let christmas = SeasonalCollection.wordRegex(SeasonalCollection.christmas.titleWords)!
    func hits(_ re: NSRegularExpression, _ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
    check(hits(christmas, "A Christmas Carol"), "a whole word")
    check(hits(christmas, "Elves and ELFS"), "a plural, any case")
    check(hits(christmas, "Home Alone 2"), "two words")
    check(!hits(christmas, "Shelf Life"), "not inside a word")
    check(!hits(christmas, "Noelle"), "not a longer word")
    let halloween = SeasonalCollection.wordRegex(SeasonalCollection.halloween.titleWords)!
    check(hits(halloween, "Trick r Treat") && hits(halloween, "The Addams Family"), "Halloween phrases")
    check(hits(SeasonalCollection.wordRegex(["a.b"])!, "x a.b y") && !hits(SeasonalCollection.wordRegex(["a.b"])!, "axb"), "words are matched literally")
    check(SeasonalCollection.wordRegex([]) == nil, "no words, no pattern")

    // Collection caches.
    let stamp = CollectionCacheKey.stamp(playlistKey: "p", kind: "m", count: 1, newest: 2)
    eq(stamp, "p|m|1|2", "stamp")
    let builtKey = CollectionCacheKey.built(stamp: stamp, sortRaw: "az", tmdbIDs: [], strongWords: ["B", "a"], categoryWords: ["Y", "x"],
                                            hiddenGroups: ["g2", "g1"], hiddenTitleKeys: ["k"])
    eq(builtKey, "built|p|m|1|2|az||a,b|x,y|g1\u{1F}g2|k", "built key layout")
    check(builtKey != CollectionCacheKey.built(stamp: stamp, sortRaw: "az", tmdbIDs: [], strongWords: ["B", "a"], categoryWords: ["Y", "x"],
                                               hiddenGroups: ["g2", "g1"], hiddenTitleKeys: []), "a hidden title changes the key")
    check(!CollectionCacheKey.isCurrent("other|p|m|1|2|", stamp: stamp), "a key of another kind is not current")
    eq(CollectionWarmup.startDelay, .seconds(5), "warm-up waits five seconds")
    eq(CollectionWarmup.pollInterval, .milliseconds(500), "warm-up checks twice a second")
    eq(CollectionWarmup.waitInterval, .seconds(2), "warm-up waits for playback")
    eq(CollectionDiskCache.memoryKeep, 12, "built lists in memory")
    let index = PlexCopyIndex(items: [movie("a"),
                                      ServerItem(ratingKey: "b", type: .movie, title: "B", year: 2000, thumb: nil, summary: nil,
                                                 partKey: nil, season: nil, episode: nil, tmdbId: ""),
                                      ServerItem(ratingKey: "c", type: .movie, title: "C", year: 2001, thumb: nil, summary: nil,
                                                 partKey: nil, season: nil, episode: nil)],
                              clean: { $0.lowercased() })
    eq(index.copy(tmdbId: "", cleanTitle: "b", year: 2000)?.ratingKey, "b", "an empty id is no id")
    eq(index.copy(tmdbId: "5", cleanTitle: "c", year: 2001)?.ratingKey, "c", "a copy with no id of its own")
    eq(index.copy(tmdbId: nil, cleanTitle: "a", year: nil), nil, "no year")

    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("aerio-cache-\(UUID().uuidString)")
    let disk = CollectionDiskCache(dir: dir)
    eq(disk.read("k")?.ids, nil, "a cache with no folder")
    disk.write("k", ids: [1, 2], buckets: [65])
    eq(disk.read("k")?.ids, nil, "ids and letters must pair up")
    disk.write("k", ids: [], buckets: [])
    eq(disk.read("k")?.ids, [], "an empty list round trips")
    disk.write("k", ids: [Int64.min, Int64.max], buckets: [0, 255])
    eq(disk.read("k")?.ids, [Int64.min, Int64.max], "the widest ids round trip")
    let file = dir.appendingPathComponent(CollectionDiskCache.fileName("k"))
    let good = (try? Data(contentsOf: file)) ?? Data()
    try? good.prefix(good.count - 3).write(to: file)
    eq(disk.read("k")?.ids, nil, "a cut-off file is a miss")
    try? Data([1, 2]).write(to: file)
    eq(disk.read("k")?.ids, nil, "a file too short for its key length")
    try? Data([200, 0, 0, 0, 65]).write(to: file)
    eq(disk.read("k")?.ids, nil, "a key length past the end")
    // Another key in the same file name (a clash) is a miss.
    var clash = Data([1, 0, 0, 0])
    clash.append(contentsOf: Array("z".utf8))
    clash.append(contentsOf: [0, 0, 0, 0])
    try? clash.write(to: file)
    eq(disk.read("k")?.ids, nil, "a file holding another key")
    check(CollectionDiskCache.fileName("a") != CollectionDiskCache.fileName("b"), "keys get their own files")
    check(CollectionDiskCache.fileName("x").hasPrefix("c") && CollectionDiskCache.fileName("x").hasSuffix(".bin"), "file name shape")
    try? Data().write(to: dir.appendingPathComponent("keep.txt"))
    for i in 0..<3 { disk.write("p\(i)", ids: [Int64(i)], buckets: [1]) }
    disk.prune(keep: 1)
    let left = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    eq(left.filter { $0.hasSuffix(".bin") }.count, 1, "prune keeps the newest")
    check(left.contains("keep.txt"), "prune leaves other files alone")
    disk.prune(keep: 5)
    try? fm.removeItem(at: dir)
    disk.prune(keep: 0)
    // A folder that cannot be made: the write is dropped quietly.
    let blocker = fm.temporaryDirectory.appendingPathComponent("aerio-blocker-\(UUID().uuidString)")
    try? Data("x".utf8).write(to: blocker)
    let blocked = CollectionDiskCache(dir: blocker.appendingPathComponent("sub"))
    blocked.write("k", ids: [1], buckets: [1])
    eq(blocked.read("k")?.ids, nil, "nothing written under a file")
    try? fm.removeItem(at: blocker)

    // Sweep lanes.
    eq(SweepLaneMark(code: 9), .done, "an unknown code reads as done")
    eq(SweepLaneMark.walking.code, 0, "walking code")
    eq(SweepLaneMark.done.code, 1, "done code")
    check(!SweepLaneMark.walking.keepsTitles, "a walking lane keeps nothing")
    check(SweepLaneMark.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)), "a cancelled NSError")
    check(!SweepLaneMark.isCancellation(NSError(domain: "other", code: NSURLErrorCancelled)), "another domain's error")
    struct Plain: Error {}
    check(!SweepLaneMark.isCancellation(Plain()), "a plain error with nothing inside")
}

private func nameTests() {
    // How a provider name is made fit to show and to match.
    let display: [(String, String)] = [
        ("EN - The Harbour Light (2021)", "The Harbour Light"),
        ("4K: Paper Planets", "Paper Planets"),
        ("[HD] (UHD) Paper Planets", "Paper Planets"),
        ("Northern Static (2023) (GB) (DUAL/ES)", "Northern Static"),
        ("Midnight Rink - 2022", "Midnight Rink"),
        ("UHD - Paper Planets [1080p]", "Paper Planets"),
        ("HD - ", "HD -"),
        ("Midnight Rink (MULTI)", "Midnight Rink"),
        ("FR: Amélie", "Amélie"),
        ("Dune: Part Two", "Dune: Part Two"),
        ("UP: A Story", "A Story"),
        ("Up", "Up"),
        ("HD", "HD"),
        ("4K", "4K"),
        ("(2021)", "(2021)"),
        ("   Spaced   ", "Spaced"),
        ("SDF Story", "SDF Story"),
        ("Heat 1995", "Heat 1995"),
    ]
    for (raw, want) in display { eq(PlaylistTitleName.cleanDisplayName(raw), want, "display name of \"\(raw)\"") }
    eq(PlaylistTitleName.strippingQualityPrefix("[4K] | Movie"), "Movie", "a quality tag, a space, then a bar")
    eq(PlaylistTitleName.strippingQualityPrefix("4K:"), "4K:", "a tag with nothing after it")
    eq(PlaylistServerLink.cleanTitle("UHD - Paper Planets [1080p]"), "paper planets", "a dash after the quality tag folds away")
    eq(PlaylistTitleName.trailingYear(in: "2 Fast 2 Furious (2003)"), "2003", "a year in the name")
    eq(PlaylistTitleName.trailingYear(in: "Blade Runner (1982) (2049)"), "1982", "the first year in the name")
    eq(PlaylistTitleName.trailingYear(in: "No Year (1850)"), "", "only 19xx and 20xx are years")
    eq(PlaylistTitleName.strippingTrailingYears("Horror (2015) (2015) "), "Horror", "every trailing year")
    eq(PlaylistTitleName.strippingTrailingYears("(2015)"), "(2015)", "a name that is only a year stays")
    eq(PlaylistServerLink.yearInName("Blade Runner (1982) (2049)"), 1982, "the link takes the first year (.backwards is ignored in a pattern search)")
    eq(PlaylistServerLink.yearInName("Untitled"), nil, "no year in the name")
    var misses = ServerMisses()
    misses.add("7", at: 3)
    check(misses.has("7", at: 3) && !misses.has("8", at: 3), "a title no server has is not looked for twice")
    check(!misses.has("7", at: 4), "until another server answers")
    misses.remove("7")
    check(!misses.has("7", at: 3), "or it is marked by hand")
    eq(MediaServerCopy.noAnswer([], "titles"), nil, "every server answered")
    eq(MediaServerCopy.noAnswer(["emby-a1"], "titles"), "Emby did not answer, so its titles could not be shown.", "one is named")
    eq(MediaServerCopy.noAnswer(["emby-a1", "jellyfin-j1", "plex"], "episodes"),
       "Emby, Jellyfin and Plex did not answer, so their episodes could not be shown.", "several are named")
    eq(PlaylistServerLink.cleanTitle("EN - Fast & Furious (2009)"), "fast and furious", "a playlist name folded")
    eq(LibraryTitle.clean("  Amélie: Le Fabuleux Destin!! "), "amelie le fabuleux destin", "a server name folded")
    eq(LibraryTitle.clean("WALL·E"), "wall e", "a middle dot splits words")
    eq(LibraryTitle.clean(""), "", "an empty name")

    // One playlist title against the server's library (MediaPlaylistWatch).
    let library = [ServerItem(ratingKey: "s1", type: .movie, title: "The Harbour Light", year: 2021, thumb: nil, summary: nil,
                              partKey: nil, season: nil, episode: nil, tmdbId: "900101"),
                   ServerItem(ratingKey: "s2", type: .movie, title: "Northern Static", year: 2023, thumb: nil, summary: nil,
                              partKey: nil, season: nil, episode: nil)]
    eq(PlaylistServerLink.link(id: "p", title: "Anything", year: nil, tmdb: "900101", in: library), "s1", "link by TMDB id")
    eq(PlaylistServerLink.link(id: "p", title: "EN - Northern Static (2023)", year: 2023, tmdb: "", in: library), "s2", "link by name, an empty id")
    eq(PlaylistServerLink.link(id: "p", title: "Northern Static", year: 2024, tmdb: nil, in: library), nil, "another year")
    eq(PlaylistServerLink.link(id: "p", title: "Northern Static", year: 2023, tmdb: nil, in: []), nil, "an empty library")

    // The playlist's copy of one server title among rows found by name (PlaylistLookup.byName).
    let rows = [PlaylistNameMatch.Row(id: "r1", tmdbId: "", year: 2020), PlaylistNameMatch.Row(id: "r2", tmdbId: nil, year: 2021),
                PlaylistNameMatch.Row(id: "r3", tmdbId: "77", year: 2021)]
    eq(PlaylistNameMatch.pick(tmdbId: "77", name: "x", year: 2021, rows: rows), "r2", "the first row the matcher pairs, in row order")
    eq(PlaylistNameMatch.pick(tmdbId: nil, name: "x", year: 2021, rows: rows), "r2", "rows under one name with one id between them are one film")
    eq(PlaylistNameMatch.pick(tmdbId: "", name: "x", year: 2020, rows: rows), "r1", "an empty id is no id")
    eq(PlaylistNameMatch.pick(tmdbId: "5", name: "x", year: 2019, rows: rows), nil, "no row that year")
    eq(PlaylistNameMatch.pick(tmdbId: nil, name: "x", year: nil, rows: rows), nil, "no year, no pair")
    eq(PlaylistNameMatch.pick(tmdbId: "1", name: "x", year: 1, rows: []), nil, "no rows")
}

// Media server pure-logic tests. Names follow the Android tests so the two suites can be compared.

import Foundation

// check, eq and FakeTransport live in Harness.swift; the newer suites are in their own files.

startWatchdog(seconds: 240)

// MARK: PlexParser (PlexParserTest)

let pinBody = #"{"id":42,"code":"ABCD"}"#
eq(PlexParser.pin(pinBody), PlexPin(id: 42, code: "ABCD"), "pin")
check(PlexParser.pin("not json") == nil, "pin: bad body")
check(PlexParser.pinToken(#"{"id":1,"authToken":null}"#) == nil, "pin token: still waiting")
eq(PlexParser.pinToken(#"{"authToken":"tok"}"#), "tok", "pin token")
eq(PlexParser.account(#"{"friendlyName":"Nick","subscription":{"active":true}}"#), PlexAccount(name: "Nick", subscriptionActive: true), "account")
eq(PlexParser.account(#"{"username":"n"}"#)?.subscriptionActive, false, "account without subscription")

let serversBody = """
[{"name":"Home","provides":"server","clientIdentifier":"abc","owned":true,"accessToken":"t1",
  "connections":[{"uri":"http://192.168.1.2:32400","local":true,"relay":false},{"uri":"https://x.plex.direct:32400","local":false,"relay":false}]},
 {"name":"Player","provides":"player","clientIdentifier":"p","accessToken":"t2","connections":[{"uri":"http://a","local":true}]},
 {"name":"NoWay","provides":"server","clientIdentifier":"n","accessToken":"t3","connections":[]},
 {"name":"Shared","provides":"server,client","clientIdentifier":"s","owned":0,"accessToken":"t4","connections":[{"uri":"https://r","local":0,"relay":1}]}]
"""
let servers = PlexParser.servers(serversBody) ?? []
eq(servers.map(\.id), ["abc", "s"], "servers: only servers with a way in")
eq(servers[0].owned, true, "owned")
eq(servers[1].owned, false, "owned 0")
eq(servers[1].connections[0].relay, true, "relay 1")
check(PlexParser.servers("{}") == nil, "servers: a wrong shape is no answer, not no servers")
eq(PlexParser.servers("[]")?.count, 0, "servers: none")

check(PlexParser.serverHasPass(#"{"MediaContainer":{"myPlexSubscription":true}}"#), "server pass true")
check(PlexParser.serverHasPass(#"{"MediaContainer":{"myPlexSubscription":"1"}}"#), "server pass 1")
check(!PlexParser.serverHasPass(#"{"MediaContainer":{}}"#), "server pass absent")

let libs = PlexParser.libraries(#"{"MediaContainer":{"Directory":[{"key":"1","title":"Movies","type":"movie"},{"key":"2","title":"Shows","type":"show"},{"key":"3","title":"Music","type":"artist"}]}}"#)
eq(libs.map(\.key), ["1", "2"], "libraries skip music")
eq(libs[1].type, .show, "library type")

let pageBody = """
{"MediaContainer":{"totalSize":120,"Metadata":[
 {"ratingKey":"10","type":"movie","title":"Dune","year":2021,"thumb":"/t/10","duration":9300000,"viewOffset":120000,
  "Guid":[{"id":"imdb://tt1"},{"id":"tmdb://438631"}],"Media":[{"Part":[{"key":"/library/parts/1/file.mkv"}]}]},
 {"ratingKey":"11","type":"episode","title":"Pilot","parentIndex":1,"index":2,"grandparentRatingKey":"9","grandparentTitle":"Show","viewCount":1,"lastViewedAt":1700000000},
 {"ratingKey":"12","type":"track","title":"Song"},
 {"type":"movie","title":"No key"}]}}
"""
let page = PlexParser.page(pageBody)!
eq(page.totalSize, 120, "page total")
eq(page.items.map(\.ratingKey), ["10", "11"], "page skips unknown and keyless rows")
eq(page.items[0].tmdbId, "438631", "tmdb guid")
eq(page.items[0].partKey, "/library/parts/1/file.mkv", "part key")
eq(page.items[0].viewOffsetMs, 120000, "view offset")
eq(page.items[1].season, 1, "episode season")
eq(page.items[1].episode, 2, "episode number")
eq(page.items[1].showKey, "9", "episode show key")
eq(page.items[1].lastViewedAt, 1700000000, "last viewed")
eq(PlexParser.page(#"{"MediaContainer":{"size":0}}"#)?.items.count, 0, "empty page")

// MARK: PlexAccess (PlexAccessTest)

let home = PlexConnection(uri: "http://10.0.0.2:32400", local: true, relay: false)
let direct = PlexConnection(uri: "https://a.plex.direct:32400", local: false, relay: false)
let directHTTP = PlexConnection(uri: "http://1.2.3.4:32400", local: false, relay: false)
let relay = PlexConnection(uri: "https://r.plex.services", local: false, relay: true)
eq(PlexAccess.preferred([relay, directHTTP, direct, home]), [home, direct, directHTTP, relay], "route order, https first")
eq(PlexAccess.route(relay), .relay, "relay route")
check(PlexAccess.awayFromHomeNote(serverHasPass: true, accountHasPass: false).contains("included"), "note: server pass")
check(PlexAccess.awayFromHomeNote(serverHasPass: false, accountHasPass: false).contains("needs a Plex Pass"), "note: neither")

// MARK: For You (BadgeKindTest, BrandTest, RecentArrivalsTest)

eq(BadgeKind.of("Request"), .request, "badge: request")
eq(BadgeKind.of("Partly Available"), .available, "badge: partly available")
eq(BadgeKind.of("New Season"), .available, "badge: new")
eq(BadgeKind.of("42%"), .downloading, "badge: percent")
eq(BadgeKind.of("In Playlist"), .playlist, "badge: in playlist")
eq(Brand.named(" netflix ", movies: false)?.id, 213, "network by name")
check(Brand.named("Netflix", movies: true) == nil, "a network is not a studio")
func added(_ key: String, _ at: Int64, show: String? = nil, season: Int? = nil, episode: Int? = nil) -> ServerItem {
    ServerItem(ratingKey: key, type: show == nil ? .movie : .episode, title: key, year: nil, thumb: nil, summary: nil,
               partKey: nil, season: season, episode: episode, addedAt: at, showKey: show)
}
let arrived = RecentArrivals.of([added("m", 90), added("e1", 100, show: "s", season: 2, episode: 1), added("e2", 80, show: "s", season: 2, episode: 2), added("old", -3_000_000)], nowSec: 200, max: 10)
eq(arrived.map(\.ratingKey), ["s", "m"], "one entry per title, newest first, old left out")
eq(arrived.map(\.label), ["New Season", "New"], "arrival labels")

// MARK: Quality steps (QualityStepsTest)

func stallAt(_ watch: inout StallWatch, _ second: Int64) -> Bool {
    _ = watch.tick(nowMs: second * 1000 - 1000, buffering: false, wantsToPlay: true)
    let dropped = watch.tick(nowMs: second * 1000, buffering: true, wantsToPlay: true)
    _ = watch.tick(nowMs: second * 1000 + 2000, buffering: false, wantsToPlay: true)
    return dropped
}
var watch = StallWatch()
check(!stallAt(&watch, 20), "first stall")
check(!stallAt(&watch, 40), "second stall")
check(stallAt(&watch, 60), "the third stall in two minutes drops a step")
var long = StallWatch()
_ = long.tick(nowMs: 0, buffering: false, wantsToPlay: true)
check(!long.tick(nowMs: 30_000, buffering: true, wantsToPlay: false), "paused is not a stall")
long.reset(nowMs: 40_000)
check(!long.tick(nowMs: 41_000, buffering: true, wantsToPlay: true), "settling after a seek")
check(long.tick(nowMs: 60_000, buffering: true, wantsToPlay: true), "one long stall drops a step")
eq(Quality.below(.original)?.maxKbps, 8_000, "first step down")
check(Quality.below(Quality.all.last!) == nil, "no step below the lowest")

// MARK: MediaScope (MediaScopeTest)

eq(MediaScope.suffix(perProfile: false, token: "p1"), "", "shared sign-in")
eq(MediaScope.suffix(perProfile: true, token: ""), "", "the default profile keeps its keys")
eq(MediaScope.suffix(perProfile: true, token: "p1"), "@prof:p1", "a profile's own keys")

// MARK: PlexPlayback (PlexPlaybackTest)

eq(PlexPlayback.fixFor(cannotPlayHere: true, httpStatus: 0, route: .local, alreadyTranscoding: false), .useTranscode, "decoder failure transcodes")
check(PlexPlayback.fixFor(cannotPlayHere: false, httpStatus: 0, route: .local, alreadyTranscoding: false) == nil, "network failure is not a fix")
check(PlexPlayback.fixFor(cannotPlayHere: true, httpStatus: 0, route: .local, alreadyTranscoding: true) == nil, "transcode only once")
if case .explain(let text)? = PlexPlayback.fixFor(cannotPlayHere: false, httpStatus: 403, route: .remote, alreadyTranscoding: false) {
    check(text.contains("away from home"), "403 away explains the pass")
} else { check(false, "403 should explain") }
if case .explain(let text)? = PlexPlayback.fixFor(cannotPlayHere: false, httpStatus: 401, route: .local, alreadyTranscoding: true) {
    check(text.contains("Check that this account"), "401 at home")
} else { check(false, "401 should explain even when transcoding") }

func ep(_ s: Int, _ e: Int, offset: Int64 = 0, views: Int = 0, seen: Int64 = 0) -> ServerItem {
    ServerItem(ratingKey: "e\(s)\(e)", type: .episode, title: "E", year: nil, thumb: nil, summary: nil, partKey: nil,
             season: s, episode: e, viewOffsetMs: offset, viewCount: views, lastViewedAt: seen)
}
check(PlexNextEpisode.pick([]) == nil, "no episodes")
eq(PlexNextEpisode.pick([ep(1, 2), ep(1, 1)])?.item.ratingKey, "e11", "new show starts at the first")
eq(PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2), ep(1, 3)])?.item.ratingKey, "e12", "next after watched")
let part = PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2, offset: 5000, seen: 10), ep(1, 3, offset: 100, seen: 20)])
eq(part?.item.ratingKey, "e13", "most recent part way")
eq(part?.resuming, true, "resuming flag")
eq(PlexNextEpisode.pick([ep(1, 1, views: 1), ep(1, 2, views: 1)])?.item.ratingKey, "e11", "all watched: back to the first")

// MARK: SeerrParser (SeerrParserTest)

let list = """
{"page":1,"totalPages":3,"results":[
 {"id":1,"mediaType":"movie","title":"Dune","releaseDate":"2021-10-22","posterPath":"/p.jpg","voteAverage":7.8,"mediaInfo":{"status":5}},
 {"id":2,"mediaType":"tv","name":"Show","firstAirDate":"2020-01-01"},
 {"id":3,"mediaType":"person","name":"Someone"},
 {"mediaType":"movie","title":"No id"},
 {"id":4,"mediaType":"movie","title":"Busy","mediaInfo":{"status":3,"downloadStatus":[{"size":1000,"sizeLeft":250,"timeLeft":"00:10:00"},{"size":1000,"sizeLeft":500,"estimatedCompletionTime":"2030-01-01T00:00:00.000Z"}]}}]}
"""
let sp = SeerrParser.page(list)!
eq(sp.items.map(\.tmdbId), [1, 2, 4], "seerr page skips people and rows without ids")
eq(sp.totalPages, 3, "total pages")
eq(sp.items[0].status, .available, "status")
eq(sp.items[0].year, 2021, "year")
eq(sp.items[0].rating, 7.8, "rating")
check(sp.items[1].rating == nil, "no rating")
eq(sp.items[1].status, .unknown, "no media info reads as unknown")
let dl = sp.items[2].download
eq(dl?.sizeBytes, 2000, "download size")
eq(dl?.leftBytes, 750, "download left")
eq(dl?.percent, 62, "download percent")
check(dl?.finishesAt != nil, "finish time known when every file says")
check(SeerrParser.page("[]") == nil, "seerr page: wrong shape")
eq(SeerrStatus.of(99), .unknown, "unknown status code")

let noTime = SeerrParser.page(#"{"results":[{"id":9,"mediaType":"movie","title":"T","mediaInfo":{"status":3,"downloadStatus":[{"size":10,"sizeLeft":5,"timeLeft":"00:01:00"},{"size":10,"sizeLeft":5}]}}]}"#)!
check(noTime.items[0].download?.finishesAt == nil, "finish time unknown when a file says nothing")

let show = """
{"id":5,"name":"Show","firstAirDate":"2019-05-05",
 "mediaInfo":{"status":4,"seasons":[{"seasonNumber":1,"status":5},{"seasonNumber":2,"status":3}],"requests":[{"status":1,"seasons":[{"seasonNumber":3}]},{"status":3,"seasons":[{"seasonNumber":4}]}]},
 "seasons":[{"seasonNumber":0},{"seasonNumber":1},{"seasonNumber":2},{"seasonNumber":3},{"seasonNumber":4}],
 "nextEpisodeToAir":{"airDate":"2026-12-20","seasonNumber":2,"episodeNumber":5}}
"""
let sd = SeerrParser.detail(show, isMovie: false)!
eq(sd.seasons.map(\.number), [1, 2, 3, 4], "specials skipped")
eq(sd.seasons.map(\.available), [true, false, false, false], "season availability")
eq(sd.seasons.map(\.requested), [false, true, true, false], "season requested; declined request is open again")
eq(sd.seasons.map(\.requestable), [false, false, false, true], "requestable")
eq(sd.nextEpisode, SeerrNextEpisode(season: 2, episode: 5, airDate: DayStamp(year: 2026, month: 12, day: 20)), "next episode")
check(SeerrParser.detail(show, isMovie: true)?.nextEpisode == nil, "a movie has no next episode")
check(SeerrParser.detail(#"{"id":5,"name":"S","nextEpisodeToAir":null}"#, isMovie: false)?.nextEpisode == nil, "null next episode")
check(SeerrParser.detail(#"{"id":5,"name":"S","nextEpisodeToAir":{"airDate":"soon","seasonNumber":1,"episodeNumber":1}}"#, isMovie: false)?.nextEpisode == nil, "bad date")
check(DayStamp("2026-12-20T00:00:00.000Z") == DayStamp(year: 2026, month: 12, day: 20), "date with a time")

let reqs = SeerrParser.requests("""
{"results":[{"type":"movie","status":2,"media":{"tmdbId":7,"status":5}},
 {"type":"tv","status":2,"media":{"tmdbId":8,"status":4},"seasons":[{"status":5},{"status":5}]},
 {"type":"tv","status":2,"media":{"tmdbId":9,"status":4},"seasons":[{"status":5},{"status":3}]},
 {"type":"x","status":2,"media":{"tmdbId":10}},{"status":2}]}
""")!
eq(reqs.map(\.tmdbId), [7, 8, 9], "requests skip unknown kinds")
eq(reqs.map(\.seasonsDone), [false, true, false], "seasons done")
eq(SeerrParser.userId(#"{"id":12,"email":"x"}"#), 12, "user id")

// MARK: SeerrAddress / SeerrReach (SeerrAddressTest, SeerrReachTest)

eq(SeerrAddress.parse("overseerr.example.com/"), .ok("https://overseerr.example.com"), "adds https, trims slash")
eq(SeerrAddress.parse("http://192.168.1.5:5055"), .ok("http://192.168.1.5:5055"), "http on a home address")
eq(SeerrAddress.parse("http://100.64.1.1:5055"), .ok("http://100.64.1.1:5055"), "mesh VPN counts as local")
eq(SeerrAddress.parse("http://example.com"), .needsHTTPS, "http to a public host")
eq(SeerrAddress.parse("http://seerr:5055"), .ok("http://seerr:5055"), "single-label host is local")
eq(SeerrAddress.parse("https://user:pw@example.com"), .invalid, "credentials in the address")
eq(SeerrAddress.parse("ftp://example.com"), .invalid, "wrong scheme")
eq(SeerrAddress.parse("   "), .invalid, "empty")
eq(SeerrAddress.parse("https://example.com/?a=1"), .invalid, "query")
eq(SeerrAddress.parse("http://172.40.0.1"), .needsHTTPS, "172.40 is public")

nonisolated(unsafe) var clock = Date(timeIntervalSince1970: 1000)
let reach = SeerrReach(now: { clock })
check(reach.worthTrying(), "reach: new")
reach.silent()
check(!reach.worthTrying(), "reach: silent")
clock = clock.addingTimeInterval(59)
check(!reach.worthTrying(), "reach: still silent at 59 s")
clock = clock.addingTimeInterval(2)
check(reach.worthTrying(), "reach: tried again after 60 s")
reach.silent(); reach.answered()
check(reach.worthTrying(), "reach: answered clears")

// MARK: DownloadEta (DownloadEtaTest)

eq(DownloadEta.parseTimeLeft("00:12:30"), 750, "time left")
eq(DownloadEta.parseTimeLeft("1.02:00:00"), 93600, "time left with days")
eq(DownloadEta.parseTimeLeft("00:00:05.123"), 5, "fraction")
check(DownloadEta.parseTimeLeft("soon") == nil, "unknown text")
check(DownloadEta.parseTimeLeft(nil) == nil, "nil text")
let t0 = Date(timeIntervalSince1970: 0)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
eq(DownloadEta.left(finishesAt: at(30), now: t0), "under 1 min left", "under a minute")
eq(DownloadEta.left(finishesAt: at(600), now: t0), "about 10 min left", "minutes")
eq(DownloadEta.left(finishesAt: at(3600), now: t0), "about 1 h left", "an hour")
eq(DownloadEta.left(finishesAt: at(5400), now: t0), "about 1 h 30 min left", "hour and minutes")
eq(DownloadEta.left(finishesAt: at(90000), now: t0), "over a day left", "a day")
check(DownloadEta.left(finishesAt: at(-5), now: t0) == nil, "passed")
check(DownloadEta.left(finishesAt: nil, now: t0) == nil, "unknown")
eq(DownloadEta.label(percent: 45, finishesAt: at(600), now: t0), "Downloading 45%, about 10 min left", "label")
eq(DownloadEta.label(percent: 45, finishesAt: nil, now: t0), "Downloading 45%", "label without a time")

// MARK: TitleActions (TitleActionTest)

eq(TitleActions.of(playable: true, status: nil, download: nil), .play(canRequestMore: false), "playable, no seerr")
eq(TitleActions.of(playable: true, status: .partiallyAvailable, download: nil), .play(canRequestMore: true), "playable, partly available")
eq(TitleActions.of(playable: false, status: nil, download: nil), .unavailable, "nothing, no seerr")
eq(TitleActions.of(playable: false, status: .unknown, download: nil), .request, "can request")
eq(TitleActions.of(playable: false, status: .pending, download: nil), .requested, "pending")
eq(TitleActions.of(playable: false, status: .processing, download: nil), .requested, "processing, no download")
eq(TitleActions.of(playable: false, status: .processing, download: SeerrDownload(sizeBytes: 100, leftBytes: 25)), .downloading(percent: 75, finishesAt: nil), "downloading")
eq(TitleActions.of(playable: false, status: .available, download: nil), .notInLibraryYet, "available but not here")
eq(TitleActions.of(playable: false, status: .blocklisted, download: nil), .unavailable, "blocklisted")

// MARK: WatchRules (WatchRulesTest)

check(WatchRules.isWatched(positionMs: 90, durationMs: 100), "watched at 90 percent")
check(!WatchRules.isWatched(positionMs: 89, durationMs: 100), "not at 89")
check(!WatchRules.isWatched(positionMs: 100, durationMs: 0), "unknown length is not watched")
check(WatchRules.sameLength(playingMs: 7_200_000, serverMs: 7_260_000), "close lengths")
check(!WatchRules.sameLength(playingMs: 7_200_000, serverMs: 8_400_000), "different cut")
check(!WatchRules.sameLength(playingMs: 0, serverMs: 8_400_000), "unknown length counts as different")
eq(WatchRules.serverResume(serverOffsetMs: 5000, serverSeenSec: 100, localUpdatedMs: 99_000), 5000, "server newer")
check(WatchRules.serverResume(serverOffsetMs: 5000, serverSeenSec: 100, localUpdatedMs: 101_000) == nil, "local newer")
check(WatchRules.serverResume(serverOffsetMs: 0, serverSeenSec: 100, localUpdatedMs: 0) == nil, "no server position")

// MARK: ContinueHide (ContinueHideTest)

check(ContinueHide.visible(lastViewedAt: 5, hiddenAt: nil), "never hidden")
check(!ContinueHide.visible(lastViewedAt: 5, hiddenAt: 5), "hidden at the same time")
check(ContinueHide.visible(lastViewedAt: 6, hiddenAt: 5), "watched again returns")
var hidden: [String: Int64] = [:]
var order: [String] = []
for i in 0..<205 { (hidden, order) = ContinueHide.hide(hidden, order: order, key: ContinueHide.movieKey("\(i)"), lastViewedAt: Int64(i)) }
eq(hidden.count, 200, "capped at 200")
check(hidden[ContinueHide.movieKey("0")] == nil && hidden[ContinueHide.movieKey("204")] != nil, "oldest drop first")
eq(ContinueHide.showKey("9"), "s:9", "show key")

// MARK: PendingReports (PendingReportsTest)

func rep(_ key: String, _ at: Int64, watched: Bool? = nil) -> PendingReports.Report {
    .init(serverId: "s", ratingKey: key, positionMs: 1, durationMs: 2, watched: watched, atMs: at)
}
var pending = PendingReports.add([], rep("a", 1))
pending = PendingReports.add(pending, rep("b", 2))
pending = PendingReports.add(pending, rep("a", 3))
eq(pending.map(\.ratingKey), ["b", "a"], "newest per title")
eq(PendingReports.decode(PendingReports.encode(pending)), pending, "round trip")
check(PendingReports.decode("garbage").isEmpty, "bad text")
check(PendingReports.isStale(rep("a", 1000), serverSeenSec: 2, nowMs: 1500), "server saw it after")
check(!PendingReports.isStale(rep("a", 1000), serverSeenSec: 0, nowMs: 1500), "fresh")
check(PendingReports.isStale(rep("a", 0), serverSeenSec: 0, nowMs: 31 * 24 * 3600 * 1000), "too old")
var many: [PendingReports.Report] = []
for i in 0..<510 { many = PendingReports.add(many, rep("k\(i)", Int64(i))) }
eq(many.count, 500, "limit")

// MARK: SeasonMarking

let seen = WatchMark(positionMs: 0, durationMs: 0, isFinished: true, updatedMs: 1)
let begun = WatchMark(positionMs: 5, durationMs: 9, isFinished: false, updatedMs: 1)
check(SeasonMarking.allWatched(["a", "b"], marks: ["a": seen, "b": seen]), "every episode watched")
check(!SeasonMarking.allWatched(["a", "b"], marks: ["a": seen, "b": begun]), "one part way")
check(!SeasonMarking.allWatched(["a", "b"], marks: ["a": seen]), "one not started")
check(!SeasonMarking.allWatched([], marks: [:]), "an empty season is not watched")
eq(SeasonMarking.label(season: 2, allWatched: false), "Mark Season 2 as Watched", "season label")
eq(SeasonMarking.label(season: 2, allWatched: true), "Mark Season 2 as Unwatched", "season label back")
func aCopy(_ key: String, position: Int64 = 0, watched: Bool = false) -> SeasonCopy {
    SeasonCopy(key: key, durationMs: 9, positionMs: position, watched: watched)
}
let season = [aCopy("a"), aCopy("b", watched: true), aCopy("c", position: 5), aCopy("d", position: 5, watched: true)]
eq(SeasonMarking.toSend(season, watched: true).map(\.key), ["a", "c", "d"], "marking watched: what is not finished on that server")
eq(SeasonMarking.toSend(season, watched: false).map(\.key), ["b", "c", "d"], "marking unwatched: what was started or seen there")
let episodeLists = [[anEpisode("11", of: "1", 1, 1, views: 1), anEpisode("12", of: "1", 1, 2)],
                    [anEpisode("emby-a1:21", of: "emby-a1:2", 1, 1, offset: 7), anEpisode("emby-a1:22", of: "emby-a1:2", 1, 2), anEpisode("emby-a1:23", of: "emby-a1:2", 1, 2)],
                    [anEpisode("jellyfin-b2:31", of: "jellyfin-b2:3", 2, 1)]]
eq(EpisodeMarks.copies(episodeLists, season: 1, episode: 1),
   [SeasonCopy(key: "11", durationMs: 40 * 60_000, positionMs: 0, watched: true),
    SeasonCopy(key: "emby-a1:21", durationMs: 40 * 60_000, positionMs: 7, watched: false)], "each server's copy of an episode, with its state")
eq(EpisodeMarks.copies(episodeLists, season: 1, episode: 2).map(\.key), ["12"], "a number a server lists twice is left out for that server")
eq(EpisodeMarks.copies(episodeLists, season: 3, episode: 1), [], "an episode no server has")

// MARK: DiscoverBadge (DiscoverBadgeTest)

eq(DiscoverBadge.of(status: .available, download: nil), "On Plex", "badge available")
eq(SourceBadge.of(onPlex: true, inPlaylist: true), "Plex + Playlist", "badge: both places")
eq(SourceBadge.of(onPlex: false, inPlaylist: true), "In Playlist", "badge: playlist only")

// MARK: BrowseCopy

eq(BrowseCopy.chip("Christmas", count: 48), "Christmas 48", "browse chip with a count")
eq(BrowseCopy.chip("Christmas", count: nil), "Christmas", "browse chip while counting")
eq(BrowseCopy.brandsTitle(movies: true), "Studios", "browse brands: movies")
eq(BrowseCopy.brandsTitle(movies: false), "Networks", "browse brands: shows")
eq(BrowseCopy.seasonShortcut(emoji: "🎄", label: "Christmas"), "🎄 Christmas →", "holiday shortcut chip")
eq(BrowseCopy.seasonShortcut(emoji: "🎄", label: "Christmas", on: true), "🎄 Christmas ×", "holiday shortcut chip while on")

// MARK: Collection speed (CollectionCacheTest, LibraryBadges)

let speedStamp = CollectionCacheKey.stamp(playlistKey: "p", kind: "m", count: 133_443, newest: 900)
eq(CollectionCacheKey.titleMatch(stamp: speedStamp, words: ["Christmas", "xmas"]),
   CollectionCacheKey.titleMatch(stamp: speedStamp, words: ["xmas", "christmas"]), "title match key ignores word order and case")
check(CollectionCacheKey.titleMatch(stamp: speedStamp, words: ["xmas"])
      != CollectionCacheKey.titleMatch(stamp: CollectionCacheKey.stamp(playlistKey: "p", kind: "m", count: 133_444, newest: 901), words: ["xmas"]),
      "an import changes the title match key")
let builtA = CollectionCacheKey.built(stamp: speedStamp, sortRaw: "az", tmdbIDs: ["1", "2"], strongWords: ["xmas"], categoryWords: [], hiddenGroups: [], hiddenTitleKeys: [])
eq(builtA, CollectionCacheKey.built(stamp: speedStamp, sortRaw: "az", tmdbIDs: ["2", "1"], strongWords: ["xmas"], categoryWords: [], hiddenGroups: [], hiddenTitleKeys: []), "built key ignores id order")
check(builtA != CollectionCacheKey.built(stamp: speedStamp, sortRaw: "az", tmdbIDs: ["1", "2", "3"], strongWords: ["xmas"], categoryWords: [], hiddenGroups: [], hiddenTitleKeys: []), "a tagged title changes the built key")
check(builtA != CollectionCacheKey.built(stamp: speedStamp, sortRaw: "year", tmdbIDs: ["1", "2"], strongWords: ["xmas"], categoryWords: [], hiddenGroups: [], hiddenTitleKeys: []), "the sort changes the built key")
check(CollectionWarmup.mayBuild(playing: false), "warm-up runs when nothing plays")
check(!CollectionWarmup.mayBuild(playing: true), "warm-up never runs alongside playback")
func plexItem(_ title: String, _ year: Int?, tmdb: String?) -> ServerItem {
    ServerItem(ratingKey: title, type: .movie, title: title, year: year, thumb: nil, summary: nil,
               partKey: nil, season: nil, episode: nil, tmdbId: tmdb)
}
let plexIndex = PlexCopyIndex(items: [plexItem("Elf", 2003, tmdb: "10719"), plexItem("Noelle", 2019, tmdb: nil),
                                      plexItem("Twin", 2001, tmdb: nil), plexItem("Twin", 2001, tmdb: nil),
                                      plexItem("Klaus", 2019, tmdb: "508965")], clean: { $0.lowercased() })
eq(plexIndex.copy(tmdbId: "10719", cleanTitle: "whatever", year: nil)?.title, "Elf", "plex index: by TMDB id")
eq(plexIndex.copy(tmdbId: nil, cleanTitle: "noelle", year: 2019)?.title, "Noelle", "plex index: by name and year")
eq(plexIndex.copy(tmdbId: nil, cleanTitle: "noelle", year: nil)?.title, nil, "plex index: a name needs a year")
eq(plexIndex.copy(tmdbId: nil, cleanTitle: "twin", year: 2001)?.title, nil, "plex index: a shared name is not a match")
eq(plexIndex.copy(tmdbId: "1", cleanTitle: "klaus", year: 2019)?.title, nil, "plex index: a title whose id says it is another")

// MARK: DetailCopy (DetailModelTest)

eq(DetailCopy.timeLeft(positionMs: 60_000 * 86 + 1_000, durationMs: 60_000 * 128), "42 min left", "time left: minutes, rounded up")
eq(DetailCopy.timeLeft(positionMs: 60_000 * 10, durationMs: 60_000 * 75), "1h 5m left", "time left: hours")
check(DetailCopy.timeLeft(positionMs: 0, durationMs: 60_000) == nil, "time left: not started")
check(DetailCopy.timeLeft(positionMs: 5_000, durationMs: 0) == nil, "time left: no length")
eq(DetailCopy.sourceBadge(onServer: true, inPlaylist: true), "Plex + Playlist", "page badge: both")
eq(DetailCopy.sourceBadge(onServer: false, inPlaylist: true), "In Playlist", "page badge: playlist")
eq(DetailCopy.sourceBadge(onServer: true, inPlaylist: false, partly: true), "Partly on Plex", "page badge: partly")
eq(DetailCopy.sourceBadge(onServer: false, inPlaylist: false), "Not on Plex yet", "page badge: neither")
eq(DetailCopy.getOnServer, "Get on Plex", "request label with the playlist playing it")
eq(DetailCopy.withTimeLeft("Resume from Plex", positionMs: 60_000, durationMs: 60_000 * 43), "Resume from Plex · 42 min left", "resume label")
eq(DetailCopy.statusBadge(.requested), "Requested", "status badge: requested")
eq(DetailCopy.statusBadge(.downloading(percent: 31, finishesAt: nil)), "Downloading 31%", "status badge: downloading")
check(DetailCopy.statusBadge(.request) == nil, "status badge: nothing asked yet")
eq(DetailCopy.statusCard(.requested, now: Date()), DetailStatus(title: "Requested for Plex", percent: nil, detail: "Waiting to be picked up"), "status card: requested")
let cardNow = Date(timeIntervalSince1970: 1_000_000)
eq(DetailCopy.statusCard(.downloading(percent: 40, finishesAt: cardNow.addingTimeInterval(600)), now: cardNow),
   DetailStatus(title: "Downloading to Plex", percent: 40, detail: "About 10 min left"), "status card: downloading")
eq(DetailCopy.statusCard(.notInLibraryYet, now: Date())?.title, "Ready on Plex", "status card: ready")
check(DetailCopy.statusCard(.request, now: Date()) == nil, "status card: none before asking")
eq(DetailCopy.statusLabel(.notInLibraryYet, now: Date()), "Not in Plex Yet", "status label: not in plex yet")
eq(DetailCopy.statusLabel(.unavailable, now: Date()), "Not Available", "status label: unavailable")
eq(DetailCopy.progress(positionMs: 30, durationMs: 120), 0.25, "progress")
check(DetailCopy.progress(positionMs: 0, durationMs: 120) == nil, "progress: not started")
eq(DetailLayout.phone([1, 2, 3, 4]).round, [1, 2, 3, 4], "phone: four fit")
eq(DetailLayout.phone([1, 2, 3, 4, 5]).round, [1, 2, 3], "phone: More takes the fourth slot")
eq(DetailLayout.phone([1, 2, 3, 4, 5]).more, [4, 5], "phone: the rest in More")
eq(DetailLayout.tv([1, 2, 3, 4], inRow: { $0 % 2 == 0 }).row, [2, 4], "tv: marked ones in the row")

// MARK: ServerMarks (ServerMarksTest)

let localMark = WatchMark(positionMs: 60_000, durationMs: 3_600_000, isFinished: false, updatedMs: 1_000_000)
eq(ServerMarks.merge(local: localMark, server: nil), localMark, "marks: no server copy")
eq(ServerMarks.merge(local: localMark, server: .init(positionMs: 0, durationMs: 3_600_000, viewCount: 1, seenSec: 500))?.isFinished, false,
   "marks: this device is newer")
eq(ServerMarks.merge(local: localMark, server: .init(positionMs: 0, durationMs: 3_600_000, viewCount: 1, seenSec: 5_000))?.isFinished, true,
   "marks: watched in Plex later")
eq(ServerMarks.merge(local: nil, server: .init(positionMs: 600_000, durationMs: 3_600_000, viewCount: 0, seenSec: 5_000))?.positionMs, 600_000,
   "marks: part way only in Plex")
eq(ServerMarks.merge(local: localMark, server: .init(positionMs: 600_000, durationMs: 1_800_000, viewCount: 0, seenSec: 5_000)), localMark,
   "marks: a different cut keeps this device's position")
check(ServerMarks.merge(local: nil, server: .init(positionMs: 0, durationMs: 1, viewCount: 0, seenSec: 5)) == nil, "marks: nothing to draw")

// MARK: StripEntry (TvShowRowFocusTest)

func watchedAt(_ at: Int64, finished: Bool = true) -> WatchMark {
    WatchMark(positionMs: 0, durationMs: 9_000, isFinished: finished, updatedMs: at)
}
let strip = ["e1", "e2", "e3", "e4"]
check(StripEntry.id(in: strip, marks: [:]) == nil, "strip entry: nothing watched")
eq(StripEntry.id(in: strip, marks: ["e3": watchedAt(90), "e1": watchedAt(50)]), "e4", "strip entry: unwatched ones before it")
eq(StripEntry.id(in: strip, marks: ["e3": watchedAt(50), "e1": watchedAt(90)]), "e2", "strip entry: went back to an earlier one")
eq(StripEntry.id(in: strip, marks: ["e2": watchedAt(90, finished: false)]), "e2", "strip entry: part way through")
eq(StripEntry.id(in: strip, marks: ["e3": watchedAt(50), "e2": watchedAt(50)]), "e4", "strip entry: marked together")
eq(StripEntry.id(in: strip, marks: ["e4": watchedAt(50)]), "e4", "strip entry: nothing after it")
// A mark any server holds steers the strip too, also one with no time on it.
let heldElsewhere = ServerMarks.merge(local: nil, server: ServerMarks.Server(positionMs: 0, durationMs: 9_000, viewCount: 1, seenSec: 0))
eq(StripEntry.id(in: strip, marks: ["e2": heldElsewhere!]), "e3", "strip entry: watched on a server only")
let newerElsewhere = ServerMarks.merge(local: watchedAt(50), server: ServerMarks.Server(positionMs: 3_000, durationMs: 9_000, viewCount: 0, seenSec: 1))
eq(StripEntry.id(in: strip, marks: ["e1": watchedAt(60), "e3": newerElsewhere!]), "e3", "strip entry: part way on a server, newer than here")

eq(BadgeKind.of("Plex + Playlist"), .available, "badge: both is available")
eq(DiscoverBadge.of(status: .partiallyAvailable, download: nil), "Partly on Plex", "badge partly")
eq(DiscoverBadge.of(status: .pending, download: nil), "Requested", "badge requested")
eq(DiscoverBadge.of(status: .processing, download: nil), "Requested", "badge processing, none yet")
eq(DiscoverBadge.of(status: .processing, download: SeerrDownload(sizeBytes: 10, leftBytes: 5)), "Downloading", "badge downloading")
check(DiscoverBadge.of(status: .unknown, download: nil) == nil, "badge: can be requested has none")

// MARK: NextEpisodeLabel (NextEpisodeLabelTest)

let today = DayStamp(year: 2026, month: 12, day: 15)
func next(_ y: Int, _ m: Int, _ d: Int) -> SeerrNextEpisode { .init(season: 2, episode: 5, airDate: DayStamp(year: y, month: m, day: d)) }
func fmt(_ d: DayStamp) -> String { "\(d.month)/\(d.day)/\(d.year)" }
eq(NextEpisodeLabel.of(next(2026, 12, 15), today: today, formatDate: fmt), "Next episode (S2 E5) today", "label today")
eq(NextEpisodeLabel.of(next(2026, 12, 16), today: today, formatDate: fmt), "Next episode (S2 E5) tomorrow", "label tomorrow")
eq(NextEpisodeLabel.of(next(2026, 12, 20), today: today, formatDate: fmt), "Next episode (S2 E5) on 12/20/2026", "label later")
eq(NextEpisodeLabel.of(next(2027, 1, 2), today: today, formatDate: fmt), "Next episode (S2 E5) on 1/2/2027", "label across a year")
check(NextEpisodeLabel.of(next(2026, 12, 14), today: today, formatDate: fmt) == nil, "label: past")
check(NextEpisodeLabel.of(nil, today: today, formatDate: fmt) == nil, "label: unknown")
eq(DayStamp(year: 2026, month: 12, day: 30).days(to: DayStamp(year: 2027, month: 1, day: 2)), 3, "days across a year")
eq(DayStamp(year: 2028, month: 2, day: 28).days(to: DayStamp(year: 2028, month: 3, day: 1)), 2, "leap year")

// MARK: RequestRules (RequestRulesTest, RequestClearTest, RequestRowsTest)

eq(RequestRules.state(requestStatus: 3, media: .unknown, downloading: false, onServer: false), .declined, "declined")
eq(RequestRules.state(requestStatus: 4, media: .unknown, downloading: false, onServer: false), .failed, "failed")
eq(RequestRules.state(requestStatus: 2, media: .available, downloading: false, onServer: true), .ready, "ready needs both")
eq(RequestRules.state(requestStatus: 2, media: .available, downloading: false, onServer: false), .notOnServerYet, "arrived but not in Plex")
eq(RequestRules.state(requestStatus: 5, media: .partiallyAvailable, downloading: false, onServer: true), .ready, "request completed")
eq(RequestRules.state(requestStatus: 2, media: .partiallyAvailable, downloading: false, onServer: true, seasonsDone: true), .ready, "seasons done")
eq(RequestRules.state(requestStatus: 2, media: .processing, downloading: true, onServer: false), .downloading, "downloading")
eq(RequestRules.state(requestStatus: 1, media: .pending, downloading: false, onServer: false), .awaitingApproval, "awaiting approval")
eq(RequestRules.state(requestStatus: 2, media: .processing, downloading: false, onServer: false), .searching, "searching")

func title(_ id: Int, _ name: String = "T") -> RequestedTitle { RequestedTitle(tmdbId: id, isMovie: true, title: name) }
func open(_ id: Int, _ s: RequestState) -> OpenRequest { OpenRequest(title: title(id), state: s) }
// Seen waiting, then arrived: announced once.
var board = RequestRules.update(board: ReadyBoard(), requests: [open(1, .searching)], playedAtMs: [:], nowMs: 100).board
check(board.waiting.contains("movie:1"), "waiting is remembered")
var upd = RequestRules.update(board: board, requests: [open(1, .ready)], playedAtMs: [:], nowMs: 200)
eq(upd.newlyReady.map(\.tmdbId), [1], "announced")
eq(upd.board.ready.first?.readyAtMs, 200, "ready time")
board = upd.board
upd = RequestRules.update(board: board, requests: [open(1, .ready)], playedAtMs: [:], nowMs: 300)
check(upd.newlyReady.isEmpty, "not announced twice")
eq(upd.board.ready.count, 1, "stays until dismissed")
// First sight of an arrived title is not announced.
upd = RequestRules.update(board: ReadyBoard(), requests: [open(2, .ready)], playedAtMs: [:], nowMs: 400)
check(upd.newlyReady.isEmpty && upd.board.ready.isEmpty, "never saw it waiting")
// Two requests for one show: arrived only when none is waiting.
let s1 = OpenRequest(title: RequestedTitle(tmdbId: 5, isMovie: false, title: "S"), state: .ready)
let s2 = OpenRequest(title: RequestedTitle(tmdbId: 5, isMovie: false, title: "S"), state: .downloading)
let b2 = RequestRules.update(board: ReadyBoard(waiting: ["tv:5"]), requests: [s1, s2], playedAtMs: [:], nowMs: 1).board
check(b2.ready.isEmpty && b2.waiting.contains("tv:5"), "a season still coming")
// Played after it arrived: leaves the row.
upd = RequestRules.update(board: board, requests: [open(1, .ready)], playedAtMs: ["movie:1": 999], nowMs: 500)
check(upd.board.ready.isEmpty, "played removes it")
// Dismiss.
let dismissedBoard = RequestRules.dismiss(board, key: "movie:1")
check(dismissedBoard.ready.isEmpty && dismissedBoard.dismissed == ["movie:1"], "dismissed")
// My Requests rows.
let rows = RequestRules.visibleOpen([open(1, .declined), open(2, .searching), open(3, .ready), open(2, .downloading)], dismissed: ["movie:1"])
eq(rows.map(\.title.tmdbId), [2], "cleared declined and ready are hidden; one row per title")
check(RequestRules.isClearable(.failed) && !RequestRules.isClearable(.searching), "clearable")

// MARK: TitleMatcher (TitleMatcherTest)

func mt(_ id: String, _ tmdb: String?, _ name: String, _ year: Int?) -> MatchTitle { .init(id: id, tmdbId: tmdb, cleanTitle: name, year: year) }
let m1 = TitleMatcher.match(
    server: [mt("p1", "100", "dune", 2021), mt("p2", "100", "dune", 2021), mt("p3", nil, "heat", 1995), mt("p4", "300", "solo", 2018)],
    playlist: [mt("a", "100", "dune", 2021), mt("b", nil, "heat", 1995), mt("c", nil, "heat", 1995), mt("d", nil, "none", 2000)])
eq(m1.links["a"], "p1", "tmdb match, same film in two libraries is one")
check(m1.links["b"] == "p3" && m1.links["c"] == "p3", "every playlist copy of a name is linked")
eq(m1.serverOnly, ["p4"], "server-only titles")
check(TitleMatcher.match(server: [mt("p1", "10", "dune", 2021)], playlist: [mt("a", nil, "dune", 2021), mt("b", "11", "dune", 2021)]).links.isEmpty, "a name shared by another film is not linked")
eq(TitleMatcher.match(server: [mt("p1", nil, "dune", 2021)], playlist: [mt("a", "10", "dune", 2021)]).links["a"], "p1", "a server item with no id takes a row that has one")
let m2 = TitleMatcher.match(server: [mt("p3", nil, "heat", 1995)], playlist: [mt("b", nil, "heat", 1995)])
eq(m2.links["b"], "p3", "title and year when unique")
let m3 = TitleMatcher.match(server: [mt("p3", nil, "heat", 1995), mt("p5", nil, "heat", 1995)], playlist: [mt("b", nil, "heat", 1995)])
check(m3.links.isEmpty, "ambiguous server titles stay unpaired")

// MARK: Plex sign-in card
check(SharedSetup.asksForPlex(household: true, signedIn: false, isChild: false, dismissed: false), "a profile with no sign-in is asked")
check(!SharedSetup.asksForPlex(household: false, signedIn: false, isChild: false, dismissed: false), "no Plex in the household")
check(!SharedSetup.asksForPlex(household: true, signedIn: true, isChild: false, dismissed: false), "already signed in")
check(!SharedSetup.asksForPlex(household: true, signedIn: false, isChild: true, dismissed: false), "a child is not asked")
check(!SharedSetup.asksForPlex(household: true, signedIn: false, isChild: false, dismissed: true), "Not Now is kept")

// MARK: SharedSetup (SharedSetupTest)

let plexA = SharedSetup.plexEntry(.init(serverId: "s1", serverName: "Home", libraries: ["2", "1"]), changedAt: 100)
let docA = SharedSetup.with([:], part: "plex", value: plexA)
eq(SharedSetup.plexOf(docA)?.libraries, ["1", "2"], "libraries read")
eq(SharedSetup.plexOf(docA)?.serverId, "s1", "server read")
let removedLater = SharedSetup.with(docA, part: "plex", value: SharedSetup.removedEntry(changedAt: 200))
check(SharedSetup.plexOf(removedLater) == nil && SharedSetup.isRemoved(removedLater, part: "plex"), "a later removal wins")
let olderCopy = SharedSetup.merge(removedLater, docA)
check(SharedSetup.isRemoved(olderCopy, part: "plex"), "an older copy cannot bring the server back")
check(SharedSetup.equal(SharedSetup.merge(docA, removedLater), SharedSetup.merge(removedLater, docA)), "merge order does not matter")
// Part by part, and unknown fields survive.
var withUnknown = plexA; withUnknown["futureField"] = "keep"
let docB = ["plex": withUnknown, "seerr": SharedSetup.seerrEntry(url: "https://s.example", changedAt: 50)] as SharedSetup.Doc
let newerPlex = SharedSetup.plexEntry(.init(serverId: "s2", serverName: "Other", libraries: nil), changedAt: 300)
let merged = SharedSetup.merge(docB, ["plex": newerPlex])
eq(SharedSetup.plexOf(merged)?.serverId, "s2", "newer plex wins")
eq(SharedSetup.seerrURL(merged), "https://s.example", "seerr part untouched")
eq((merged["plex"] as? SharedSetup.Doc)?["futureField"] as? String, "keep", "unknown field kept")
check(SharedSetup.plexOf(merged)?.libraries == nil, "all libraries when absent")
let unknownPart = SharedSetup.merge(["somethingNew": ["x": 1, "changedAt": 5] as SharedSetup.Doc], docA)
check(unknownPart["somethingNew"] != nil, "an unknown part is kept")

// MARK: Clients over a fake transport

let seerrFake = FakeTransport { req in
    if req.url.hasSuffix("/auth/plex") { return MediaHTTPResponse(status: 200, body: "{}", setCookie: "connect.sid=abc123; Path=/; HttpOnly") }
    return MediaHTTPResponse(status: 200, body: "{\"results\":[],\"totalPages\":1}")
}
let seerrClient = SeerrClient(transport: seerrFake, baseURL: "https://seerr.example")
let signIn = await seerrClient.signIn(plexToken: "T")
eq(signIn, SeerrSignIn.ok(session: "connect.sid=abc123"), "sign in keeps only the session pair")
check(seerrFake.requests.first?.body.flatMap { String(data: $0, encoding: .utf8) }?.contains("authToken") == true, "sign in sends the Plex token in the body")
_ = await seerrClient.search("a b", session: "connect.sid=abc123")
check(seerrFake.requests.last?.url.contains("query=a%20b") == true, "a space is encoded as %20")
eq(seerrFake.requests.last?.headers["Cookie"], "connect.sid=abc123", "the session goes in the Cookie header")
check(seerrFake.requests.last?.url.hasPrefix("https://seerr.example/api/v1/search") == true, "calls the versioned API")

let blocked = SeerrClient(transport: FakeTransport { _ in MediaHTTPResponse(status: 403, body: "<html>error code: 1010</html>") }, baseURL: "https://s.example")
eq(await blocked.signIn(plexToken: "T"), SeerrSignIn.blocked, "a protection page is not a refusal")
let down = SeerrClient(transport: FakeTransport { _ in nil }, baseURL: "https://s.example")
eq(await down.signIn(plexToken: "T"), SeerrSignIn.unreachable, "no answer is unreachable")

let plexFake = FakeTransport { _ in nil }
let plexClient = PlexClient(transport: plexFake, clientId: "client-1")
let link = PlexLink(connection: PlexConnection(uri: "https://plex.example:32400", local: false, relay: false), serverHasPass: false)
check(plexClient.playbackURL(link, partKey: "/library/parts/9/file.mkv")?.absoluteString == "https://plex.example:32400/library/parts/9/file.mkv", "direct play address")
check(!(plexClient.playbackURL(link, partKey: "/library/parts/9/file.mkv")?.absoluteString.contains("X-Plex-Token") ?? true), "the token is never in the address")
eq(plexClient.playbackHeaders(token: "TOK")["X-Plex-Token"], "TOK", "the token travels in a header")
let tc = plexClient.transcodeURL(link, ratingKey: "42", session: "sess")?.absoluteString ?? ""
check(tc.contains("directStream=1") && tc.contains("session=sess") && !tc.contains("TOK"), "transcode keeps direct stream and carries no token")

// MARK: MediaSharedStore

let storeSuite = "aerio.media-tests.\(UUID().uuidString)"
let store = UserDefaults(suiteName: storeSuite)!
check(MediaSharedStore.current(store).isEmpty, "nothing set up sends nothing")
var cfg = MediaServerConfig()
cfg.plexServerId = "s1"; cfg.plexServerName = "Home"; cfg.seerrURL = "https://seerr.example"
store.set(try! JSONEncoder().encode(cfg), forKey: MediaSharedStore.configKey)
let legacy = MediaSharedStore.current(store)
eq(SharedSetup.plexOf(legacy)?.serverId, "s1", "a setup made before sharing existed is sent")
eq(SharedSetup.seerrURL(legacy), "https://seerr.example", "the request server is sent too")
check(MediaSharedStore.stored(store).isEmpty, "that fallback is not stored")
MediaSharedStore.record(part: SharedSetup.plex, value: SharedSetup.removedEntry(changedAt: 500), store)
check(SharedSetup.isRemoved(MediaSharedStore.current(store), part: SharedSetup.plex), "a recorded removal beats the old setup")
eq(SharedSetup.seerrURL(MediaSharedStore.current(store)), "https://seerr.example", "other parts stay")
let sigA = MediaSharedStore.signature(store)
MediaSharedStore.record(part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: "https://other.example", changedAt: 600), store)
check(sigA != MediaSharedStore.signature(store), "a change changes the signature")
let beforeDoc = MediaSharedStore.current(store)
let afterDoc = SharedSetup.merge(beforeDoc, [SharedSetup.plex: SharedSetup.plexEntry(.init(serverId: "s2", serverName: "B", libraries: nil), changedAt: 700)])
eq(MediaSharedStore.changedParts(before: beforeDoc, after: afterDoc), Set([SharedSetup.plex]), "only the changed part is reported")
store.removePersistentDomain(forName: storeSuite)

// MARK: Plex watchlist (PlexWatchlistTest)
let wlBody = #"{"MediaContainer":{"Metadata":[{"ratingKey":"abc1","type":"movie","title":"Heat","year":1995,"Guid":[{"id":"imdb://tt0113277"},{"id":"tmdb://949"}]},{"ratingKey":"abc2","type":"show","title":"Severance","year":2022,"Guid":[{"id":"tmdb://95396"}]},{"ratingKey":"abc3","type":"episode","title":"Not a title"},{"type":"movie","title":"No key"}]}}"#
let wl = PlexParser.watchlist(wlBody)
eq(wl.map(\.discoverKey), ["abc1", "abc2"], "watchlist keeps movies and shows")
eq(wl[0].tmdbId, "949", "watchlist TMDB id")
check(wl[0].isMovie && !wl[1].isMovie, "watchlist kinds")
check(PlexParser.watchlist("nope").isEmpty, "watchlist: bad body")
check(PlexParser.watchlist(#"{"MediaContainer":{}}"#).isEmpty, "watchlist: empty container")
let nested = #"{"MediaContainer":{"SearchResults":[{"SearchResult":[{"Metadata":{"x":1}}]}],"Metadata":[{"ratingKey":"k","type":"movie","title":"Heat","year":1995}]}}"#
eq(PlexParser.watchlist(nested).map(\.discoverKey), ["k"], "search results nested in groups are read")
eq(PlexWatchMatch.pick(wl, title: "Anything", year: nil, isMovie: true, tmdbId: "949")?.discoverKey, "abc1", "match by TMDB id")
eq(PlexWatchMatch.pick(wl, title: "HEAT", year: 1995, isMovie: true, tmdbId: nil)?.discoverKey, "abc1", "match by name and year")
check(PlexWatchMatch.pick(wl, title: "Heat", year: 2001, isMovie: true, tmdbId: nil) == nil, "a different year is not a match")
check(PlexWatchMatch.pick(wl, title: "Heat", year: 1995, isMovie: false, tmdbId: nil) == nil, "a movie is not a show")

// MARK: First-run media server step

check(MediaSetupRules.shows(childOnly: false, connected: false), "setup step shows on a new adult device")
check(!MediaSetupRules.shows(childOnly: true, connected: false), "setup step skipped on a child-only device")
check(!MediaSetupRules.shows(childOnly: false, connected: true), "setup step skipped when already connected")
check(!MediaSetupRules.asksSameAccount(adultProfiles: 1), "one adult: no account question")
check(MediaSetupRules.asksSameAccount(adultProfiles: 2), "two adults: the account question")
eq(MediaSetupRules.onSeerrPort("https://192-168-1-5.abc123.plex.direct:32400"), "http://192.168.1.5:5055", "a plex.direct name gives its home address")
eq(MediaSetupRules.onSeerrPort("http://10.0.0.4:32400/web"), "http://10.0.0.4:5055", "path dropped, port 5055")
eq(MediaSetupRules.onSeerrPort("https://abc.plex.direct:32400"), nil, "a plex.direct name with no address is skipped")
eq(MediaSetupRules.onSeerrPort("https://tv.example.com"), nil, "an internet host is not tried over http")
let setupConns = [
    PlexConnection(uri: "https://192-168-1-5.h.plex.direct:32400", local: true, relay: false),
    PlexConnection(uri: "https://203-0-113-9.h.plex.direct:32400", local: false, relay: false),
    PlexConnection(uri: "https://192-168-1-5.h.plex.direct:8443", local: true, relay: true),
]
eq(MediaSetupRules.candidates(synced: "https://requests.example.com", plexConnections: setupConns, dispatcharrURL: "http://192.168.1.5:9191"),
   ["https://requests.example.com", "http://192.168.1.5:5055"], "synced address first, home addresses once, relay and remote skipped")
eq(MediaSetupRules.candidates(synced: nil, plexConnections: [], dispatcharrURL: "http://nas.local:9191"), ["http://nas.local:5055"], "the Dispatcharr host is tried")
eq(MediaSetupRules.candidates(synced: nil, plexConnections: [], dispatcharrURL: nil), [], "nothing to try")
eq(MediaSetupCopy.finishTitle(server: "Basement"), "Your home uses Plex on Basement. Sign in to finish.", "sign in to finish names the server")
eq(MediaSetupCopy.finishTitle(server: nil), "Your home uses Plex. Sign in to finish.", "sign in to finish without a name")
let finderFake = FakeTransport { req in
    req.url.hasPrefix("http://b:5055") ? MediaHTTPResponse(status: 200, body: "{}") : nil
}
eq(await MediaRequestFinder(transport: finderFake).find(["http://a:5055", "http://b:5055"]), "http://b:5055", "the finder returns the one that answers")
eq(await MediaRequestFinder(transport: FakeTransport { _ in nil }).find(["http://a:5055"]), nil, "the finder finds nothing when nothing answers")
check(finderFake.requests.allSatisfy { $0.timeout <= 3 }, "the finder uses short timeouts")

// MARK: SweepLaneMark (Android SweepTimeoutsTest parity: a failed group is set aside, titles kept)
eq(SweepLaneMark(code: 0), .walking, "lane code 0 is still walking")
eq(SweepLaneMark(code: 1), .done, "lane code 1 is done")
eq(SweepLaneMark(code: 2), .setAside, "lane code 2 is set aside")
eq(SweepLaneMark.setAside.code, 2, "set aside is stored as 2")
eq(SweepLaneMark.of("Comedy", done: ["Comedy"], setAside: ["Comedy"]), .setAside, "set aside wins over done")
eq(SweepLaneMark.of("Drama", done: ["Drama"], setAside: []), .done, "a finished group is done")
eq(SweepLaneMark.of("Kids", done: [], setAside: []), .walking, "an untouched group is walking")
check(SweepLaneMark.setAside.skipsOnResume && SweepLaneMark.done.skipsOnResume && !SweepLaneMark.walking.skipsOnResume,
      "a resumed refresh skips done and set-aside groups only")
check(SweepLaneMark.setAside.keepsTitles && !SweepLaneMark.done.keepsTitles, "only a set-aside group keeps its titles past cleanup")

// MARK: Review fixes (Android RequestGateTest, RequestPollingTest, SeasonShortcutTest parity)

check(RequestAccess.allowed(requestServer: true, isChild: false), "requests: request server set up, adult profile")
check(!RequestAccess.allowed(requestServer: true, isChild: true), "requests: a child never sees a request prompt")
check(!RequestAccess.allowed(requestServer: false, isChild: false), "requests: nothing without a request server")

func openReq(_ id: Int, _ state: RequestState) -> OpenRequest {
    OpenRequest(title: RequestedTitle(tmdbId: id, isMovie: true, title: "T\(id)"), state: state)
}
let notYetKey = requestKey(tmdbId: 1, isMovie: true)
var pollCounts: [String: Int] = [:]
for _ in 0..<3 { pollCounts = RequestPolling.count(pollCounts, requests: [openReq(1, .notOnServerYet), openReq(2, .downloading)]) }
eq(pollCounts, [notYetKey: 3], "polling: each check counts a title still not on the server, nothing else")
eq(RequestPolling.count(pollCounts, requests: [openReq(1, .downloading)]), [:], "polling: a title that moved on starts over")
let waitingKeys: Set<String> = [notYetKey, requestKey(tmdbId: 2, isMovie: true)]
eq(RequestPolling.polled(waiting: waitingKeys, counts: pollCounts), waitingKeys, "polling: under the bound both are still checked")
eq(RequestPolling.polled(waiting: waitingKeys, counts: [notYetKey: RequestPolling.maxNotOnServerChecks]),
   [requestKey(tmdbId: 2, isMovie: true)], "polling: a title checked enough times is left alone")
check(RequestPolling.mayRun(playing: false) && !RequestPolling.mayRun(playing: true), "background work waits while something plays")
let oldBoard = try! JSONDecoder().decode(ReadyBoard.self, from: Data(#"{"waiting":["movie:1"],"ready":[],"dismissed":[]}"#.utf8))
eq(oldBoard.notOnServerChecks, nil, "a board saved before the check counts still reads")

eq(SeasonShortcut.isOn(season: "christmas", active: nil), false, "holiday shortcut is off with no filter")
eq(SeasonShortcut.isOn(season: "christmas", active: "christmas"), true, "holiday shortcut is on while its collection is the filter")
eq(SeasonShortcut.isOn(season: "christmas", active: "halloween"), false, "holiday shortcut is off beside another collection")
eq(SeasonShortcut.isOn(season: String?.none, active: nil), false, "no holiday in season, never on")
eq(SeasonShortcut.mark(on: false), "\u{2192}", "an off shortcut shows the arrow")
eq(SeasonShortcut.mark(on: true), "\u{00D7}", "an on shortcut shows the cross that clears it")

eq(PlaySourceLabel.resume(server: "Plex", positionMs: 5_000), "Resume from Plex", "continue: a part watched movie resumes from Plex")
eq(PlaySourceLabel.resume(server: "Plex", positionMs: 0), "Play from Plex", "continue: an unstarted title plays from Plex")
eq(PlaySourceLabel.resume(server: "Plex", positionMs: 5_000, season: 1, episode: 2), "Resume S1 E2 from Plex", "continue: an episode names itself and the server")
eq(PlaySourceLabel.resume(server: "Plex", positionMs: 0, season: 2, episode: 1), "Play S2 E1 from Plex", "continue: the next episode plays from Plex")
eq(ContinueLabels.play(server: "Plex", resuming: true, named: true), "Resume from Plex", "continue: a Plex entry names Plex")
eq(ContinueLabels.play(server: nil, resuming: true, named: true), "Resume from Playlist", "continue: a playlist entry names the playlist with a server set up")
eq(ContinueLabels.play(server: nil, resuming: false, named: false), "Play", "continue: without a server there is nothing to name")
eq(ContinueLabels.fromBeginning(server: "Plex", named: true), "Play from Beginning on Plex", "continue: start over on Plex")
eq(ContinueLabels.fromBeginning(server: nil, named: true), "Play from Beginning in Playlist", "continue: start over in the playlist")
eq(ContinueLabels.fromBeginning(server: nil, named: false), "Play from Beginning", "continue: start over, unnamed")

let newerStamp = CollectionCacheKey.stamp(playlistKey: "p", kind: "m", count: 133_444, newest: 901)
check(CollectionCacheKey.isCurrent(builtA, stamp: speedStamp), "a built list from this catalog is kept")
check(!CollectionCacheKey.isCurrent(builtA, stamp: newerStamp), "a built list from before an import is dropped")
check(CollectionCacheKey.isCurrent(CollectionCacheKey.titleMatch(stamp: speedStamp, words: ["xmas"]), stamp: speedStamp), "a title match from this catalog is kept")
check(!CollectionCacheKey.isCurrent(CollectionCacheKey.titleMatch(stamp: CollectionCacheKey.stamp(playlistKey: "p", kind: "m", count: 133_443, newest: 9000), words: ["xmas"]), stamp: speedStamp),
      "a stamp that only starts like this one is another catalog")

struct WrappedNetwork: Error { let inner: Error }
check(SweepLaneMark.isCancellation(CancellationError()), "a cancelled task is a cancellation")
check(SweepLaneMark.isCancellation(URLError(.cancelled)), "a cancelled request is a cancellation")
check(!SweepLaneMark.isCancellation(URLError(.timedOut)), "a timeout is a failure, not a cancellation")
check(SweepLaneMark.isCancellation(WrappedNetwork(inner: URLError(.cancelled))) { ($0 as? WrappedNetwork)?.inner },
      "a cancellation wrapped in the app's network error is still one")
check(!SweepLaneMark.isCancellation(WrappedNetwork(inner: URLError(.notConnectedToInternet))) { ($0 as? WrappedNetwork)?.inner },
      "a wrapped network failure is a failure")

// MARK: Browse tile art (Android BrowseArtParseTest parity)

func artJSON(_ text: String) -> Data { Data(text.utf8) }
eq(BrowseArtParse.key(Brand(id: 2, label: "Disney", isStudio: true)), "brand:studio:2", "art key: a studio")
eq(BrowseArtParse.key(Brand(id: 2, label: "ABC", isStudio: false)), "brand:network:2", "art key: a network with the same id is another tile")
eq(BrowseArtParse.collectionKey("christmas"), "collection:christmas", "art key: a collection")
eq(BrowseArtParse.logoURL(artJSON(#"{"id":2,"logo_path":"/wdrCwmRnLFJhEoH8GSfymY85KHT.png","name":"Disney"}"#)),
   "https://image.tmdb.org/t/p/w300/wdrCwmRnLFJhEoH8GSfymY85KHT.png", "logo: w300 from logo_path")
eq(BrowseArtParse.logoURL(artJSON(#"{"id":2,"logo_path":null}"#)), nil, "logo: none when TMDB has none")
eq(BrowseArtParse.logoURL(artJSON("not json")), nil, "logo: a broken answer is a miss")
let keywordAnswer = artJSON(#"{"results":[{"id":5,"name":"easter island"},{"id":207317,"name":"Christmas"},{"id":9,"name":"christmas eve"}]}"#)
eq(BrowseArtParse.keywordID(keywordAnswer, name: "christmas"), 207317, "keyword: the exact name, any case")
eq(BrowseArtParse.keywordID(keywordAnswer, name: "easter"), nil, "keyword: a near name is not a match")
eq(BrowseArtParse.keywordID(artJSON(#"{"results":[]}"#), name: "christmas"), nil, "keyword: none found")
eq(BrowseArtParse.backdropURL(artJSON(#"{"results":[{"id":1,"backdrop_path":null},{"id":2,"backdrop_path":"/a.jpg"},{"id":3,"backdrop_path":"/b.jpg"}]}"#)),
   "https://image.tmdb.org/t/p/w780/a.jpg", "backdrop: the first movie that has one, w780")
eq(BrowseArtParse.backdropURL(artJSON(#"{"results":[{"id":1}]}"#)), nil, "backdrop: none when no movie has one")

eq(BrowseArtParse.drawsWhite(key: "brand:studio:174"), false, "Warner Bros. logo keeps its colors")
eq(BrowseArtParse.drawsWhite(key: "brand:network:174"), true, "AMC logo is drawn white")
eq(BrowseArtParse.drawsWhite(key: "brand:network:2"), false, "ABC logo keeps its colors")


// MARK: Merging request server titles into a list (SuggestionsTest, RequestableResultsTest)

func mergedList(_ library: [String], _ others: [String]) -> [String] {
    let order = Suggestions.mergePlaces(libraryCount: library.count, othersCount: others.count) { l, o in
        library[l] == others[o] ? 0 : (library[l] < others[o] ? -1 : 1)
    }
    return (0..<order.count).map { i -> String in
        switch order.place(i) {
        case .library(let at): return library[at]
        case .other(let at): return others[at]
        }
    }
}
eq(mergedList(["b", "d", "f"], ["a", "c", "e", "g"]), ["a", "b", "c", "d", "e", "f", "g"], "merge puts each added title in its place")
let tieOrder = Suggestions.mergePlaces(libraryCount: 2, othersCount: 1) { l, _ in l == 0 ? 0 : 1 }
eq(tieOrder.place(0), .library(0), "merge keeps the library first on a tie")
eq(tieOrder.place(1), .other(0), "merge puts the tie after it")
eq(mergedList([], ["x"]), ["x"], "merge with no library")
eq(mergedList(["x"], []), ["x"], "merge with nothing added")
var mergeReads = 0
let bigOrder = Suggestions.mergePlaces(libraryCount: 2600, othersCount: 3) { l, o in
    mergeReads += 1
    let value = l * 2, added = [1, 2001, 5001][o]
    return value == added ? 0 : (value < added ? -1 : 1)
}
check(mergeReads <= 3 * 13, "merge reads the library only at its search points (\(mergeReads))")
eq(bigOrder.place(1), .other(0), "merge: first added title")
eq(bigOrder.place(1002), .other(1), "merge: second added title")
eq(bigOrder.place(2503), .other(2), "merge: last added title")
eq(bigOrder.place(2602), .library(2599), "merge: the library's last title")
eq(bigOrder.count, 2603, "merge: size")
eq(Suggestions.alternate([1, 3, 5], [2, 4]), [1, 2, 3, 4, 5], "alternate takes the lists in turn")
eq(Suggestions.alternate([Int](), [7]), [7], "alternate with an empty library")

let facts = { (k: String, y: Int?, r: Double?) in MediaSortFacts(sortKey: k, year: y, rating: r, addedAt: nil) }
check(MediaSortFacts.compare(facts("alpha", nil, nil), facts("beta", nil, nil), sortRaw: "titleAZ") < 0, "sort: A to Z")
check(MediaSortFacts.compare(facts("alpha", nil, nil), facts("beta", nil, nil), sortRaw: "titleZA") > 0, "sort: Z to A")
check(MediaSortFacts.compare(facts("b", 2020, nil), facts("a", nil, nil), sortRaw: "yearNewest") < 0, "sort: an unknown year goes last")
check(MediaSortFacts.compare(facts("b", 2001, nil), facts("a", 2020, nil), sortRaw: "yearOldest") < 0, "sort: oldest first")
check(MediaSortFacts.compare(facts("b", nil, 7.5), facts("a", nil, nil), sortRaw: "ratingHigh") < 0, "sort: rated before unrated")
eq(MediaSortFacts.compare(facts("a", 2000, 5), facts("a", 2000, 5), sortRaw: "ratingHigh"), 0, "sort: same facts tie")

eq(RequestableResults.kept(owned: [("heat", 1995)], found: [("heat", 1995), ("heat", 2013), ("ronin", 1998)]), [1, 2],
   "requestable: the same title and year is already there")
eq(RequestableResults.kept(owned: [("heat", 1995)], found: [("heat", nil)]), [], "requestable: no year counts by name")
eq(RequestableResults.kept(owned: [], found: [("heat", nil)]), [0], "requestable: nothing owned keeps all")

eq(BrowseTileHue.index("Disney"), 4, "tile tint: the same as Android's for Disney")
eq(BrowseTileHue.index("Christmas"), 2, "tile tint: Christmas")
eq(BrowseTileHue.index("Halloween"), 5, "tile tint: Halloween")
eq(BrowseTileHue.index("Netflix"), 2, "tile tint: a negative hash still picks a tint")

// MARK: Collections kept on disk (CollectionCacheTest)

let diskDir = FileManager.default.temporaryDirectory.appendingPathComponent("aerio-collections-\(UUID().uuidString)")
let disk = CollectionDiskCache(dir: diskDir)
disk.write("built|k1", ids: [5, -2, 900_000_000_000], buckets: Array("A#Z".utf8))
let diskHit = disk.read("built|k1")
eq(diskHit?.ids ?? [], [5, -2, 900_000_000_000], "disk cache: ids round trip")
eq(diskHit?.buckets ?? [], Array("A#Z".utf8), "disk cache: rail letters round trip")
check(disk.read("built|k2") == nil, "disk cache: another key misses")
eq(CollectionDiskCache.fileName("built|k1"), CollectionDiskCache.fileName("built|k1"), "disk cache: a key keeps its file")
for i in 0..<30 { disk.write("built|n\(i)", ids: [Int64(i)], buckets: [65]) }
let diskFiles = (try? FileManager.default.contentsOfDirectory(atPath: diskDir.path)) ?? []
check(diskFiles.filter { $0.hasSuffix(".bin") }.count <= CollectionDiskCache.filesKeep, "disk cache: old files are pruned")
try? FileManager.default.removeItem(at: diskDir)

// MARK: The wider suite (one file each)

let ported = checks
await plexClientTests()
print("plexClientTests done, \(checks) checks")
await seerrClientTests()
print("seerrClientTests done, \(checks) checks")
await sessionTests()
print("sessionTests done, \(checks) checks")
await multiServerTests()
print("multiServerTests done, \(checks) checks")
await serverWatchTests()
print("serverWatchTests done, \(checks) checks")
await transportTests()
print("transportTests done, \(checks) checks")
parserRobustnessTests()
sharedFixtureTests()
embyShareTests()
await embyTests()
print("embyTests done, \(checks) checks")
await embySignInTests()
print("embySignInTests done, \(checks) checks")
await jellyfinTests()
await jellyfinSignInTests()
await serverMixTests()
await performanceBudgetTests()
print("Jellyfin and server mixes done, \(checks) checks")
syncTests()
logicTests()
await reviewFixTests()
watchEverywhereTests()
serverShowSourceTests()
print("\(ported) checks ported from Android, \(checks - ported) in the wider suite")

print("\(checks) checks, \(failures) failures")
if failures == 0 { print("ALL TESTS PASSED") } else { exit(1) }

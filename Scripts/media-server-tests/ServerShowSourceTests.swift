// ServerShowSource: a title only a media server has, on the playlist title page.

import Foundation

private func ep(_ key: String, season: Int?, number: Int?, offset: Int64 = 0, views: Int = 0,
                seen: Int64 = 0, duration: Int64 = 1_800_000) -> ServerItem {
    var item = ServerItem(ratingKey: key, type: .episode, title: key, year: nil, thumb: nil, summary: nil,
                          partKey: "/parts/\(key)", season: season, episode: number)
    item.durationMs = duration
    item.viewOffsetMs = offset
    item.viewCount = views
    item.lastViewedAt = seen
    return item
}

func serverShowSourceTests() {
    let standIn = ServerOnlyMarks.standInServerID
    // The page id names the title's global key, and only a stand-in's id is read back.
    eq(ServerShowSource.pageID("201"), "ms:201", "page id")
    eq(ServerShowSource.key(id: "ms:201", serverID: standIn), "201", "page id key")
    eq(ServerShowSource.key(id: "ms:emby-abc:9", serverID: standIn.lowercased()), "emby-abc:9", "another server's key, any case")
    eq(ServerShowSource.key(id: "plexlib:77", serverID: standIn), "77", "a library tile's key")
    eq(ServerShowSource.key(id: "ms:201", serverID: UUID().uuidString), nil, "a playlist id is no server title")
    eq(ServerShowSource.key(id: "plex:5", serverID: standIn), nil, "a Continue Watching entry is not a title")
    eq(ServerShowSource.key(id: "ms:", serverID: standIn), nil, "no key")
    check(ServerOnlyMarks.isServerMark(vodID: ServerShowSource.pageID("201"), serverID: standIn), "a page item's marks never sync")

    // Seasons in order, episodes in order, an episode with no season with the specials.
    let seasons = ServerShowSource.seasons([ep("2-2", season: 2, number: 2), ep("1-1", season: 1, number: 1),
                                            ep("2-1", season: 2, number: 1), ep("x", season: nil, number: nil)])
    eq(seasons.map(\.number), [0, 1, 2], "season order")
    eq(seasons[2].episodes.map(\.ratingKey), ["2-1", "2-2"], "episode order")
    eq(seasons[0].episodes.map(\.ratingKey), ["x"], "no season number is season 0")
    eq(ServerShowSource.seasons([]), [], "no episodes, no seasons")

    // The server's place in each episode is the page's mark.
    eq(ServerShowSource.mark(ep("a", season: 1, number: 1)), nil, "never played: no mark")
    eq(ServerShowSource.mark(ep("a", season: 1, number: 1, views: 1, seen: 100)),
       WatchMark(positionMs: 1_800_000, durationMs: 1_800_000, isFinished: true, updatedMs: 100_000), "watched through")
    eq(ServerShowSource.mark(ep("a", season: 1, number: 1, offset: 600_000, seen: 200)),
       WatchMark(positionMs: 600_000, durationMs: 1_800_000, isFinished: false, updatedMs: 200_000), "part way")
    eq(ServerShowSource.mark(ep("a", season: 1, number: 1, offset: 60_000, views: 2, seen: 300))?.isFinished, false,
       "part way again after a full watch is part way")
    eq(ServerShowSource.mark(ep("a", season: 1, number: 1, views: 1))?.updatedMs, 1, "a mark with no time is the oldest")
    let marks = ServerShowSource.marks([ep("a", season: 1, number: 1, views: 1), ep("b", season: 1, number: 2)])
    eq(Array(marks.keys), ["a"], "marks by global key, unplayed left out")

    // A mark made here shows at once, as the server will have it.
    let part = ep("c", season: 1, number: 3, offset: 90_000, seen: 10)
    let watched = ServerShowSource.marked(part, watched: true, nowSec: 500)
    eq([watched.viewOffsetMs, Int64(watched.viewCount), watched.lastViewedAt], [0, 1, 500], "marked watched")
    eq(ServerShowSource.marked(ep("d", season: 1, number: 4, views: 3), watched: true, nowSec: 9).viewCount, 3, "a count already there stays")
    let unwatched = ServerShowSource.marked(watched, watched: false, nowSec: 600)
    eq(ServerShowSource.mark(unwatched), nil, "marked unwatched: no mark")
    eq(unwatched.lastViewedAt, 500, "unwatching does not move the time")

    // Where a movie resumes, and its length.
    var movie = ServerItem(ratingKey: "m", type: .movie, title: "M", year: 2020, thumb: nil, summary: nil,
                           partKey: "/p", season: nil, episode: nil)
    eq(ServerShowSource.resumeMs(movie), 0, "not started")
    movie.viewOffsetMs = 42_000
    eq(ServerShowSource.resumeMs(movie), 42_000, "part way")
    movie.viewCount = 1
    eq(ServerShowSource.resumeMs(movie), 0, "watched through: from the start")
    eq(ServerShowSource.runtime(5_820_000), "97 min", "runtime rounds up")
    eq(ServerShowSource.runtime(0), "", "no runtime")
}

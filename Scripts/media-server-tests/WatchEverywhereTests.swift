// A title on a server and in the playlist is at one place wherever it is played (Android
// WatchEverywhereTest, PlexPlaybackTest and PlexContinueTest). The rules only: the rows themselves
// are SwiftData, which this build does not hold.

import Foundation

func watchEverywhereTests() {
    oneEpisodeTests()
    playlistCopyTests()
    continueReplacedTests()
}

private func seenEp(_ s: Int, _ e: Int, offset: Int64 = 0, views: Int = 0, seen: Int64 = 0) -> ServerItem {
    ServerItem(ratingKey: "\(s)\(e)", type: .episode, title: "E", year: nil, thumb: nil, summary: nil, partKey: nil,
               season: s, episode: e, viewOffsetMs: offset, viewCount: views, lastViewedAt: seen)
}

private func oneEpisodeTests() {
    // An old episode left part way, others watched since.
    let old = PlexNextEpisode.pick([seenEp(1, 1), seenEp(1, 2, offset: 500, seen: 10), seenEp(1, 3), seenEp(1, 4, views: 1, seen: 20), seenEp(1, 5)])
    eq(old?.item.ratingKey, "15", "the episode played last decides, not an older one part way")
    eq(old?.resuming, false, "and the next one starts at its beginning")
    let half = PlexNextEpisode.pick([seenEp(1, 1, views: 1, seen: 20), seenEp(1, 2, offset: 500, seen: 10)])
    eq(half?.item.ratingKey, "12", "the next one was started before")
    eq(half?.resuming, true, "so it goes on")
    eq(PlexNextEpisode.pick([seenEp(1, 1, views: 1, seen: 20), seenEp(1, 2, views: 1, seen: 20), seenEp(1, 3)])?.item.ratingKey, "13",
       "marked at one moment: the furthest")
    eq(PlexNextEpisode.pick([seenEp(1, 1, offset: 5, seen: 9), seenEp(1, 2, views: 1, seen: 20)])?.item.ratingKey, "11",
       "the last episode was watched: back to the one part way")

    let show = [seenEp(1, 1, views: 1, seen: 10), seenEp(1, 2), seenEp(1, 3)]
    func picked(_ season: Int, _ seenMs: Int64) -> String? {
        PlexNextEpisode.pick(show, playlist: .init(season: season, episode: 3, resuming: true, seenMs: seenMs))
            .map { "\($0.item.ratingKey) \($0.resuming)" }
    }
    eq(picked(1, 10_000), "13 true", "the playlist's next episode is the server's too")
    eq(picked(1, 9_999), "12 false", "watched on the server since")
    eq(picked(9, 10_000), "12 false", "an episode the server lacks")
}

private func playlistCopyTests() {
    typealias Place = PlaylistCopyRules.Place
    let hour: Int64 = 3_600_000
    func moved(_ here: Place?, _ at: Int64, finished: Bool = false) -> Place {
        PlaylistCopyRules.moved(here, positionMs: at, durationMs: hour, finished: finished)
    }
    eq(moved(nil, 5_000), Place(positionMs: 5_000, durationMs: hour, isFinished: false), "first played on the server")
    eq(moved(Place(positionMs: 9_000, durationMs: hour, isFinished: true), 5_000), Place(positionMs: 5_000, durationMs: hour, isFinished: false),
       "watched before and played again")
    eq(moved(Place(positionMs: 0, durationMs: 0, isFinished: false), 5_000), Place(positionMs: 5_000, durationMs: hour, isFinished: false),
       "queued, of unknown length")
    let cut: Int64 = 1_200_000
    eq(moved(Place(positionMs: 111_000, durationMs: cut, isFinished: false), 5_000), Place(positionMs: 111_000, durationMs: cut, isFinished: false),
       "another cut keeps its own place")
    eq(moved(Place(positionMs: cut, durationMs: cut, isFinished: true), 5_000), Place(positionMs: 0, durationMs: cut, isFinished: false),
       "another cut watched before starts again")
    eq(moved(Place(positionMs: 111_000, durationMs: cut, isFinished: false), 3_500_000, finished: true),
       Place(positionMs: cut, durationMs: cut, isFinished: true), "watched is watched in any cut")

    func resume(_ at: Int64 = 500_000, _ duration: Int64 = 3_600_000, finished: Bool = false, updated: Int64 = 20_000) -> Int64? {
        PlaylistCopyRules.resume(Place(positionMs: at, durationMs: duration, isFinished: finished), updatedMs: updated,
                                 serverDurationMs: hour, serverSeenSec: 10)
    }
    eq(resume(), 500_000, "the playlist's copy was watched later")
    eq(resume(updated: 10_000), nil, "the server saw it last")
    eq(resume(500_000, cut), nil, "another length is another place")
    eq(resume(finished: true), nil, "finished there")
    eq(resume(0), nil, "never started there")

    func one(_ n: Int) -> PlaylistEpisode { PlaylistEpisode(id: "ep-\(n)", title: "E\(n)", posterURL: nil, streamURL: nil, season: 1, episode: n) }
    let all = [one(1), one(2), one(3)]
    eq(PlaylistCopyRules.find(in: all, season: 1, episode: 2), .init(episode: one(2), later: [one(3)]), "by number, with what follows")
    eq(PlaylistCopyRules.find(in: all, season: 2, episode: 2), nil, "an episode the playlist lacks")
    let saved: [PlaylistCopyRules.Listed] = [.init(episode: one(4), later: nil), .init(episode: one(1), later: [one(2), one(3), one(4), one(5)])]
    eq(PlaylistCopyRules.find(saved: saved, season: 1, episode: 1), saved[1], "a saved row with its queue")
    eq(PlaylistCopyRules.find(saved: saved, season: 1, episode: 3), .init(episode: one(3), later: [one(4), one(5)]), "queued after a saved one")
    eq(PlaylistCopyRules.find(saved: saved, season: 1, episode: 4), .init(episode: one(4), later: [one(5)]), "a row with no queue takes another's")
    eq(PlaylistCopyRules.find(saved: [saved[0]], season: 1, episode: 4), saved[0], "nothing says what follows")
    eq(PlaylistCopyRules.find(saved: saved, season: 1, episode: 9), nil, "never saved nor queued")
}

private func continueReplacedTests() {
    let movie = PlexContinueEntry(item: ServerItem(ratingKey: "5", type: .movie, title: "M", year: nil, thumb: nil, summary: nil,
                                                  partKey: nil, season: nil, episode: nil))
    func film(_ at: Int64) -> Bool { ServerContinue.replaces(movie, lastViewedSec: at, here: .init(watchedAtMs: 1_000_000)) }
    check(!film(1_100), "the report of a play here arrives moments later")
    check(!film(1_120), "two minutes is not yet more than two")
    check(film(1_200), "a movie watched elsewhere since")
    let second = PlexContinueEntry(item: seenEp(1, 2))
    func show(_ at: Int64, _ season: Int, _ episode: Int) -> Bool {
        ServerContinue.replaces(second, lastViewedSec: 5_000, here: .init(watchedAtMs: at, season: season, episode: episode))
    }
    check(show(1_000_000, 1, 1), "episode 2 on the server is newer than episode 1 here")
    check(show(1_000_000, 2, 2), "another season's episode 2")
    check(!show(1_000_000, 1, 2), "the same episode keeps this app's entry")
    check(!show(6_000_000, 1, 1), "watched here last")
}

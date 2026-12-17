import Foundation

struct Row: ContinueWatchingRow {
    let vodID: String
    var vodType = "episode"
    var serverID: String? = "a"
    var seriesID: String? = "7"
    var positionMs: Int32 = 0
    var isFinished = false
    let updatedAt: Date
}

func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

var failures = 0
@MainActor func expect(_ name: String, _ rows: [Row], _ ids: [String]) {
    let got = ContinueWatching.rows(rows).map(\.vodID)
    if got != ids {
        print("FAIL \(name): expected \(ids), got \(got)")
        failures += 1
    }
}

expect("queued next episode is listed",
       [Row(vodID: "e1", isFinished: true, updatedAt: at(1)), Row(vodID: "e2", updatedAt: at(2))],
       ["e2"])
expect("unplayed episode of an unwatched series is left out",
       [Row(vodID: "e1", updatedAt: at(1)),
        Row(vodID: "other", seriesID: "8", isFinished: true, updatedAt: at(2))],
       [])
expect("a finished episode on another server does not count",
       [Row(vodID: "e1", serverID: "b", isFinished: true, updatedAt: at(1)), Row(vodID: "e2", updatedAt: at(2))],
       [])
expect("unplayed movie is left out",
       [Row(vodID: "m", vodType: "movie", seriesID: nil, updatedAt: at(1))],
       [])
expect("one row per series, newest first",
       [Row(vodID: "e2", positionMs: 5, updatedAt: at(1)),
        Row(vodID: "m", vodType: "movie", seriesID: nil, positionMs: 5, updatedAt: at(2)),
        Row(vodID: "e3", positionMs: 5, updatedAt: at(3))],
       ["e3", "m"])

if failures > 0 { exit(1) }
print("continue watching: all passed")

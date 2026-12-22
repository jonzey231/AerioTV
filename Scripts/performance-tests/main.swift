// Each job is timed at one size and at four times that size, on the same machine a moment apart, so a
// slow machine changes nothing. Four times the data takes about four times as long, a little more once
// it no longer fits the processor's cache; a loop inside a loop takes sixteen. The limit is eight.

import Foundation

var failures = 0

func milliseconds(_ job: () -> Bool, _ what: String) -> Double {
    var best = Double.infinity
    // The quickest of three: anything else the machine does only ever adds time.
    for _ in 0..<3 {
        let start = DispatchTime.now().uptimeNanoseconds
        let right = job()
        best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        if !right { print("FAIL: \(what) gave the wrong answer"); exit(1) }
    }
    return best
}

/// `make` builds the list outside the timed part; the job says whether its answer was right.
@MainActor func grows(_ what: String, from size: Int, _ make: (Int) -> () -> Bool) {
    let small = make(size), large = make(size * 4)
    _ = small()   // so neither size pays for a cold start
    var ratio = 0.0
    for _ in 0..<3 {
        let one = milliseconds(small, what), four = milliseconds(large, what)
        // A job that did no work would pass anything.
        guard one >= 1, four > one else {
            print("FAIL: \(what) was too quick to measure: \(one) ms and \(four) ms"); failures += 1; return
        }
        ratio = four / one
        print(String(format: "%@: %d in %.1f ms, %d in %.1f ms, %.1f times as long", what, size, one, size * 4, four, ratio))
        if ratio <= 8 { return }
        // A busy machine can spoil one run, so a near miss is timed again. This far out is no accident.
        if ratio > 12 { break }
    }
    print(String(format: "FAIL: %@ takes %.1f times as long for four times the data", what, ratio)); failures += 1
}

let now = Date(timeIntervalSince1970: 1_790_000_000)

func playlist(_ size: Int) -> String {
    "#EXTM3U\n" + (0..<size).map { i in
        "#EXTINF:-1 tvg-id=\"station.\(i)\" tvg-chno=\"\(i)\" tvg-logo=\"http://a.test/\(i).png\" group-title=\"Group \(i % 40)\",Channel \(i)\nhttp://a.test/live/\(i).ts\n"
    }.joined()
}

grows("reading an M3U", from: 5_000) { size in
    let text = playlist(size)
    return { M3UParser.parse(content: text).count == size }
}

grows("reading an M3U file", from: 5_000) { size in
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("aerio-performance-\(size).m3u")
    try! playlist(size).write(to: file, atomically: true, encoding: .utf8)
    return { (try? M3UParser.parseFile(at: file))?.count == size }
}

grows("reading an XMLTV guide", from: 5_000) { size in
    let rows = (0..<size).map { i in
        "<programme start=\"20260923183000 +0000\" stop=\"20260923190000 +0000\" channel=\"station.\(i % 400)\"><title>Show \(i)</title><desc>A synopsis long enough to look real.</desc><category>News</category></programme>"
    }.joined(separator: "\n")
    let data = Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv>\n" + rows + "\n</tv>").utf8)
    return { XMLTVParser.parse(data: data).count == size }
}

grows("comparing a day of the guide", from: 20_000) { size in
    let cached = (0..<size).map { i in
        let start = now.addingTimeInterval(Double(i / 400) * 1800)
        return EPGDiffRow(rowID: "\(i)", channelID: "station.\(i % 400)", start: start, end: start.addingTimeInterval(1800), title: "Show \(i)")
    }
    let fetched = cached.map { row in var r = row; r.rowID = nil; return r }
    return { EPGDayDiff.compute(fetched: fetched, cached: cached, inScope: nil, now: now).writes == 0 }
}

/// `size` channels with twelve programs each; one channel's last program is the only match.
func guide(_ size: Int) -> (channels: [LiveSearchChannel], programs: [String: [LiveSearchProgram]]) {
    let channels = (0..<size).map { LiveSearchChannel(id: "c\($0)", name: "Channel \($0)", number: "\($0)") }
    var programs: [String: [LiveSearchProgram]] = [:]
    for (i, channel) in channels.enumerated() {
        programs[channel.id] = (0..<12).map { slot in
            let start = now.addingTimeInterval(Double(slot) * 1800)
            return LiveSearchProgram(title: i == size - 1 && slot == 11 ? "Needle" : "Show \(slot)", subTitle: nil, start: start, end: start.addingTimeInterval(1800))
        }
    }
    return (channels, programs)
}

grows("indexing the guide for search", from: 1_000) { size in
    let (_, programs) = guide(size)
    return { LiveProgramIndex(programs: programs).firstMatch(channelID: "c\(size - 1)", query: "needle", now: now) != nil }
}

grows("searching Live TV", from: 1_000) { size in
    let (channels, programs) = guide(size)
    let index = LiveProgramIndex(programs: programs)
    return { LiveSearchMatcher.search(channels, query: "needle", index: index, now: now).orderedIDs == ["c\(size - 1)"] }
}

grows("matching server titles to the playlist", from: 5_000) { size in
    // Half by TMDB id, half by title and year.
    func titles(_ prefix: String) -> [MatchTitle] {
        (0..<size).map { MatchTitle(id: "\(prefix)\($0)", tmdbId: $0 % 2 == 0 ? "\($0)" : nil, cleanTitle: "title \($0)", year: 1980 + $0 % 40) }
    }
    let server = titles("s"), rows = titles("p")
    return {
        let result = TitleMatcher.match(server: server, playlist: rows)
        return result.links.count == size && result.serverOnly.isEmpty
    }
}

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) failures"); exit(1) }

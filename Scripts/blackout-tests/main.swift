import Foundation

// Top-level variables in main.swift belong to the main actor, so whatever
// touches them has to as well.
var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}

func flat(_ v: UInt8) -> LumaFrame { LumaFrame(width: 4, height: 4, luma: Array(repeating: v, count: 16)) }
let still = [flat(80), flat(80), flat(80)]
let moving = [flat(20), flat(90), flat(160)]

// Judge: only a still picture is ever a blackout.
check(BlackoutJudge.judge(moving, noticeText: "Unavailable", reference: flat(20)) == .live, "moving is live")
check(BlackoutJudge.judge(still, noticeText: "Not available in your region", reference: nil) == .blackout(.noticeText), "notice")
check(BlackoutJudge.judge(still, noticeText: nil, reference: flat(84)) == .blackout(.sameAsBlackout), "same slate")
check(BlackoutJudge.judge([flat(2), flat(2)], noticeText: nil, reference: nil) == .blackout(.blank), "blank")
check(BlackoutJudge.judge(still, noticeText: "Pre-game show", reference: flat(200)) == .stillUnknown, "still card kept")
check(BlackoutJudge.judge([flat(80)], noticeText: nil, reference: nil) == .unreadable, "one frame")

// Text.
check(BlackoutText.looksLikeBlackout("This program is\nNOT  AVAILABLE"), "line breaks")
check(BlackoutText.looksLikeBlackout("This isn\u{2019}t available"), "curly quote")
check(!BlackoutText.looksLikeBlackout("Final score"), "plain text")
check(!BlackoutText.looksLikeBlackout(nil), "nil text")

// URL.
check(BlackoutFeedURL.forHash("http://h:9191/proxy/ts/stream/abc?output_format=mpegts", "f00")
      == "http://h:9191/proxy/ts/stream/f00?output_format=mpegts", "hash url")
check(BlackoutFeedURL.forHash("http://h/proxy/ts/stream/abc?output_format=hls", "f00")
      == "http://h/proxy/ts/stream/f00?output_format=mpegts", "hls back to ts")
check(BlackoutFeedURL.forHash("http://h/live/1.ts", "f00") == nil, "not a proxy url")

@MainActor func markTests() {
    var now = Date()
    var marks = BlackoutFeedTracker(clock: { now })
    marks.markBlackedOut("c", 1)
    check(marks.isBlackedOut("c", 1) && !marks.isBlackedOut("d", 1), "marked per channel")
    now = now.addingTimeInterval(BlackoutFeedTracker.defaultTTL + 1)
    check(!marks.isBlackedOut("c", 1), "mark expired")
}

// Marks expire.
markTests()

// Walk.
@MainActor final class Fake: BlackoutWalkPorts {
    var pictures: [Int: [LumaFrame]] = [:]
    var text: [Int: String] = [:]
    var dead: Set<Int> = []
    var played: [Int] = []
    var textReads = 0
    var playing = 0
    func sample() async -> FrameSample? {
        let id = playing
        return FrameSample(frames: pictures[id] ?? still, readText: { self.textReads += 1; return self.text[id] })
    }
    func play(_ feed: BlackoutFeed) async -> Bool {
        played.append(feed.id); playing = feed.id
        return !dead.contains(feed.id)
    }
    func progress(position: Int, total: Int, feed: BlackoutFeed) {}
}
let feeds = (1...3).map { BlackoutFeed(id: $0, name: "F\($0)", hash: "h\($0)") }

// Locals, not globals: an actor-isolated global can't be passed inout to an
// async call.
@MainActor func walkTests() async {
    var t = BlackoutFeedTracker()
    var fake = Fake()
    fake.pictures = [3: moving]
    var result = await BlackoutWalker.walk(channelID: "c", feeds: feeds, currentFeedID: nil,
                                           reference: flat(80), tracker: &t, ports: fake)
    check(result == .found(feeds[2], skipped: [feeds[0], feeds[1]]), "finds third feed")
    check(fake.played == [2, 3], "order")
    check(fake.textReads == 1, "moving picture is never read")

    t = BlackoutFeedTracker()
    fake = Fake()
    fake.dead = [2]
    result = await BlackoutWalker.walk(channelID: "c", feeds: feeds, currentFeedID: 1,
                                       reference: flat(80), tracker: &t, ports: fake)
    check(result == .allBlackedOut(skipped: feeds), "all blacked out")
    fake.played = []
    result = await BlackoutWalker.walk(channelID: "c", feeds: feeds, currentFeedID: 1,
                                       reference: flat(80), tracker: &t, ports: fake)
    check(fake.played == [2, 3], "a second press looks again")
}
await walkTests()

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }

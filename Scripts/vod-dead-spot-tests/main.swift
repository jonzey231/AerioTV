import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}
let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
let hour: Int32 = 3_600_000

// A new session first, then further ahead each time, then back.
var spot = VodDeadSpot()
check(spot.next(positionMs: 600_000, durationMs: hour, now: at(0)) == .freshSession(atMs: 600_000), "fresh first")
check(spot.isRecovering && !spot.hasSkipped, "recovering, nothing skipped")
check(spot.next(positionMs: 600_000, durationMs: hour, now: at(20)) == .skip(toMs: 610_000), "skip 10")
check(spot.hasSkipped, "skipped")
check(spot.next(positionMs: 0, durationMs: hour, now: at(40)) == .skip(toMs: 630_000), "position 0 while restarting")
check(spot.next(positionMs: 630_000, durationMs: hour, now: at(60)) == .skip(toMs: 660_000), "skip 30")
check(spot.next(positionMs: 660_000, durationMs: hour, now: at(80)) == .skip(toMs: 720_000), "skip 60")
check(spot.next(positionMs: 720_000, durationMs: hour, now: at(100)) == .goBack(toMs: 600_000), "go back")
check(!spot.isRecovering, "gave up")
check(spot.next(positionMs: 600_000, durationMs: hour, now: at(120)) == nil, "stays given up")

// Playing on past the spot, going back, or time passing starts afresh.
spot = VodDeadSpot()
_ = spot.next(positionMs: 600_000, durationMs: hour, now: at(0))
check(spot.next(positionMs: 640_000, durationMs: hour, now: at(60)) == .freshSession(atMs: 640_000), "played on")
check(spot.next(positionMs: 300_000, durationMs: hour, now: at(80)) == .freshSession(atMs: 300_000), "went back")
check(spot.next(positionMs: 300_000, durationMs: hour, now: at(300)) == .freshSession(atMs: 300_000), "later")

// Never into the last minute, never with an unknown length, never at the start.
spot = VodDeadSpot()
_ = spot.next(positionMs: hour - 65_000, durationMs: hour, now: at(0))
check(spot.next(positionMs: hour - 65_000, durationMs: hour, now: at(20)) == .goBack(toMs: hour - 65_000), "end guard")
spot = VodDeadSpot()
_ = spot.next(positionMs: 600_000, durationMs: 0, now: at(0))
check(spot.next(positionMs: 600_000, durationMs: 0, now: at(20)) == .goBack(toMs: 600_000), "unknown length")
spot = VodDeadSpot()
check(spot.next(positionMs: 0, durationMs: hour, now: at(0)) == nil, "never started")

// A new session id, everything else kept.
func fresh(_ s: String) -> String? {
    VodDeadSpot.freshSessionURL(URL(string: s)!, now: t0, random: 4321)?.absoluteString
}
check(fresh("http://host:9191/proxy/vod/episode/ab-12/vod_1_2?m3u_account_id=3")
      == "http://host:9191/proxy/vod/episode/ab-12/vod_1000000000_4321?m3u_account_id=3", "replaces the session")
check(fresh("http://host/base/proxy/vod/movie/ab-12") == "http://host/base/proxy/vod/movie/ab-12/vod_1000000000_4321", "adds a session")
check(fresh("http://host/movie/user/pass/1.mkv") == nil, "other servers")
check(fresh("http://host/proxy/ts/stream/ab-12") == nil, "live")

if failures > 0 { print("\(failures) FAILED"); exit(1) }
print("ALL TESTS PASSED")

// TMDB art pass playback hold: the catalog walk waits while anything plays,
// the rows on screen do not.

import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL \(line): \(msg)") }
}

check(TMDBArtPlaybackHold.mustWait(isPriority: false, playbackActive: true), "catalog walk waits during playback")
check(!TMDBArtPlaybackHold.mustWait(isPriority: false, playbackActive: false), "catalog walk runs when idle")
check(!TMDBArtPlaybackHold.mustWait(isPriority: true, playbackActive: true), "on-screen titles resolve during playback")
check(!TMDBArtPlaybackHold.mustWait(isPriority: true, playbackActive: false), "on-screen titles resolve when idle")
check(TMDBArtPlaybackHold.pollSeconds > 0, "poll interval is positive")

print("\(checks) checks, \(failures) failures")
if failures == 0 { print("ALL TESTS PASSED") } else { exit(1) }

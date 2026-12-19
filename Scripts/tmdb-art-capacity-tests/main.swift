// TMDB art cache capacity: the catalog walk stops at a full cache, and shown
// titles are re-stamped so pruning keeps them.

import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL \(line): \(msg)") }
}

let cap = 60_000
check(!TMDBArtCapacity.walkMustStop(isCached: false, cachedCount: cap - 1, max: cap), "walk goes on below the cap")
check(TMDBArtCapacity.walkMustStop(isCached: false, cachedCount: cap, max: cap), "walk stops at the cap")
check(TMDBArtCapacity.walkMustStop(isCached: false, cachedCount: cap + 4, max: cap), "walk stops over the cap")
check(!TMDBArtCapacity.walkMustStop(isCached: true, cachedCount: cap, max: cap), "retrying a cached miss never stops the walk")

let now = Date(timeIntervalSince1970: 10 * TMDBArtCapacity.restampAfterSeconds)
let day = TMDBArtCapacity.restampAfterSeconds
check(TMDBArtCapacity.needsRestamp(hasPoster: true, at: now.addingTimeInterval(-day - 1), now: now), "shown title older than a day is re-stamped")
check(!TMDBArtCapacity.needsRestamp(hasPoster: true, at: now.addingTimeInterval(-day), now: now), "exactly a day old is left alone")
check(!TMDBArtCapacity.needsRestamp(hasPoster: true, at: now.addingTimeInterval(-1), now: now), "fresh stamp is left alone")
check(!TMDBArtCapacity.needsRestamp(hasPoster: false, at: Date(timeIntervalSince1970: 0), now: now), "a miss is never re-stamped")

print("\(checks) checks, \(failures) failures")
if failures == 0 { print("ALL TESTS PASSED") } else { exit(1) }

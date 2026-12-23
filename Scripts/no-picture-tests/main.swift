import Foundation

// Top-level variables in main.swift belong to the main actor, so whatever
// touches them has to as well.
var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}

// The stall watchdog's own sentence (AVPStallWatchdog in App/TSHLSRemuxer.swift).
let verdict = "ready but no renderable video (audio-only / undecodable video)"

// Two fresh pipelines, then the card, and the card stays.
check(NoPictureLadder.freshPipelines == 2, "two fresh pipelines")
check(NoPictureLadder.next(reason: verdict, attempts: 0) == .freshPipeline, "first verdict: fresh pipeline")
check(NoPictureLadder.next(reason: verdict, attempts: 1) == .freshPipeline, "second verdict: fresh pipeline")
check(NoPictureLadder.next(reason: verdict, attempts: 2) == .card, "third verdict: card")
check(NoPictureLadder.next(reason: verdict, attempts: 3) == .card, "past the budget: still the card")
check(NoPictureLadder.next(reason: verdict, attempts: 50) == .card, "never back to a retry")
check(NoPictureLadder.next(reason: verdict, attempts: -1) == .freshPipeline, "a negative count is none spent")

// Only this reason: every other live failure keeps its own path.
let others = [
    "playback frozen (clock stuck at 12.00s while not paused)",
    "never became ready (~12s at .unknown)",
    "ingest failed: HTTP 503 | reason=No available streams for this channel",
    "ingest failed: HTTP 404",
    "ingest failed: The request timed out.",
    "no video samples",
    "persistent fetch error -12888 x3",
    "item failed (unknown error)",
    "",
]
for reason in others {
    check(!NoPictureLadder.applies(reason), "not this ladder: \(reason)")
    check(NoPictureLadder.next(reason: reason, attempts: 0) == nil, "no step: \(reason)")
    check(NoPictureLadder.next(reason: reason, attempts: 5) == nil, "no card: \(reason)")
}
check(NoPictureLadder.applies(verdict), "the verdict applies")

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }

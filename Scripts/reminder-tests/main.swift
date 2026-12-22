import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what)") }
}

typealias Showing = MovedReminders.Showing
let minute: TimeInterval = 60
let start = Date(timeIntervalSince1970: 1_800_000_000)
let threeHoursBefore = start.addingTimeInterval(-180 * 60)
let wholeGuide = start.addingTimeInterval(24 * 3600)

@MainActor func show(_ title: String, _ offset: Double, length: Double = 30) -> Showing {
    Showing(title: title, start: start.addingTimeInterval(offset * 60), end: start.addingTimeInterval((offset + length) * 60))
}

@MainActor func target(_ channels: [[Showing]], title: String = "Match", at saved: Date? = nil, until: Date? = nil,
            now: Date? = nil, taken: (Showing) -> Bool = { _ in false }) -> Showing? {
    MovedReminders.target(title: title, start: saved ?? start, channels: channels, loadedUntil: until ?? wholeGuide,
                          now: now ?? threeHoursBefore, taken: taken)
}

check(target([[show("News", 0), show("Match", 20)]]) == show("Match", 20), "follows a program that moved later")
check(target([[show("Match", -45), show("News", 0)]]) == show("Match", -45), "follows a program that moved earlier")
check(target([[show("Match", 0), show("Match", 30)]]) == nil, "a program still there is never swapped for a repeat")
check(target([[show("Match", 0), show("Match", 30)]], at: start.addingTimeInterval(0.4)) == nil,
      "a part of a second is the same showing")
check(target([[show("News", 0), show("Match", 60)]]) == show("Match", 60), "an hour away is in reach")
check(target([[show("News", 0), show("Match", 61)]]) == nil, "more than an hour is not")
check(target([[show("Match", -30), show("Match", 15), show("Match", 50)]]) == show("Match", 15), "the nearest showing wins")
check(target([[show("Match", -30), show("Match", 30)]]) == nil, "two equally near is no guess")
let two = [show("Match", 10), show("Match", 40)]
check(target([two], taken: { $0 == two[0] }) == nil, "a showing that has a reminder is not taken")
let early = [show("Match", -40), show("News", 0)]
check(target([early], until: start.addingTimeInterval(39 * minute)) == nil, "waits when a nearer showing may not be loaded")
check(target([early], until: start.addingTimeInterval(40 * minute)) == early[0], "goes on when it is loaded")
check(target([[show("Match", -50, length: 10), show("News", 0)]], now: start.addingTimeInterval(-30 * minute)) == nil,
      "a showing that is over is not followed")
check(target([[show("News", 0), show("Match Highlights", 30)]]) == nil, "another title is not followed")
check(target([[]]) == nil && target([]) == nil, "no guide, no change")
let full = "The Championship Final, Live From The Riverside Stadium, With Studio Guests"
check(target([[show("News", 0), show(full, 20)]], title: String(full.prefix(60))) == show(full, 20), "a title shortened by sync matches")
check(target([[show(full, 0), show(full, 30)]], title: String(full.prefix(60))) == nil, "and is found still there")
let moved = [show("News", 0), show("Match", 20)]
check(target([moved, []]) == show("Match", 20) && target([moved, moved]) == show("Match", 20), "channels with one name that agree")
check(target([moved, [show("Match", 0)]]) == nil && target([moved, [show("Match", 40)]]) == nil
      && target([moved, [show("News", 0)]]) == nil, "channels with one name that do not")
check(MovedReminders.waiting(start: start, now: start.addingTimeInterval(-6 * minute)), "waiting before the alert")
check(!MovedReminders.waiting(start: start, now: start.addingTimeInterval(-5 * minute)), "not after it")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("ALL TESTS PASSED")

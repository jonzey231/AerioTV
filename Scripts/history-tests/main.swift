import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what)") }
}

check(CatchupHistoryLimit.capped(channelDays: 7, limitDays: 0) == 7, "All keeps the server's reach")
check(CatchupHistoryLimit.capped(channelDays: 7, limitDays: 3) == 3, "the limit shortens")
check(CatchupHistoryLimit.capped(channelDays: 2, limitDays: 14) == 2, "the limit never lengthens")
check(CatchupHistoryLimit.capped(channelDays: 0, limitDays: 3) == 0, "no archive stays none")
check(CatchupHistoryLimit.choices.map(CatchupHistoryLimit.label) == ["1 Day", "3 Days", "7 Days", "14 Days", "All"],
      "same wording as Android")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("all history tests passed")

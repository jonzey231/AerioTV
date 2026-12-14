import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what)") }
}

check(StandardFiller.isStandard(id: "dummy-standard-12-3"), "server filler id")
check(!StandardFiller.isStandard(id: "dummy-custom-1-21"), "the user's dummy EPG is kept")
check(!StandardFiller.isStandard(id: "17284"), "real program id")
check(!StandardFiller.isStandard(id: nil), "integer ids decode as no string")

let start = Date(timeIntervalSince1970: 1_800_000_000)
let block = start.addingTimeInterval(4 * 3600)
check(StandardFiller.isStored(title: "News 1", channelName: "News 1", start: start, end: block), "stored filler")
check(!StandardFiller.isStored(title: "News 1", channelName: "News 1", start: start,
                               end: start.addingTimeInterval(3600)), "one hour show named like the channel")
check(!StandardFiller.isStored(title: "Movie", channelName: "News 1", start: start, end: block), "other title")
check(!StandardFiller.isStored(title: "", channelName: "", start: start, end: block), "unnamed channel")
check(!StandardFiller.isStored(title: "News 1", channelName: nil, start: start, end: block), "unknown channel")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("all filler tests passed")

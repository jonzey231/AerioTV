import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}

let ids = (1...1000).map { "c\($0)" }

// Small playlists take the single full read.
check(GuideLaunchBatches.slices(order: Array(ids.prefix(60))).isEmpty, "60 channels: no batches")

// 60, then up to 300, in guide order.
let s = GuideLaunchBatches.slices(order: ids)
check(s.count == 2, "two early batches")
check(s.first == Array(ids.prefix(60)), "first 60")
check(s.last == Array(ids[60..<300]), "then up to 300")

// Fewer than 300 channels: the second batch takes the rest.
let s2 = GuideLaunchBatches.slices(order: Array(ids.prefix(100)))
check(s2.count == 2 && s2[1].count == 40, "second batch is the rest")

// Rows on screen lead, without repeats.
let s3 = GuideLaunchBatches.slices(order: ids, first: ["c500", "c1", "c500"])
check(s3[0].first == "c500" && s3[0][1] == "c1" && s3[0][2] == "c2", "on-screen first")
check(Set(s3.flatMap { $0 }).count == s3.flatMap { $0 }.count, "no id twice")

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }

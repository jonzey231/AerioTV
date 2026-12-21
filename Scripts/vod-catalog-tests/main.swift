import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0
func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL main.swift:\(line): \(msg)") }
}

func movie(_ i: Int) -> VODDisplayItem {
    VODDisplayItem(movie: VODMovie(
        id: "k\(i)", name: "\(i % 2 == 0 ? "A" : "B") title \(String(format: "%05d", i))", posterURL: nil,
        backdropURL: nil, rating: "", plot: "", genre: "", releaseDate: "\(1950 + i % 70)", duration: "", cast: "",
        director: "", imdbID: "", categoryID: "", categoryName: i % 10 == 0 ? "Kids" : "Drama", streamURL: nil,
        containerExtension: "", serverID: UUID()))
}

/// Whether `body`, on another thread, ends while the catalog's connections are held.
func ends(_ store: VODCatalogStore, holdingRows: Bool, within seconds: Double,
          _ body: @escaping @Sendable () -> Void) -> Bool {
    var ended = false
    store.holdingConnections(rows: holdingRows) {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { body(); done.signal() }
        ended = done.wait(timeout: .now() + seconds) == .success
    }
    return ended
}

let total = 5_000
let query = VODCatalogQuery(playlistKey: "p1", kind: .movie, hiddenGroups: [], hiddenTitleKeys: [],
                            genre: nil, onlyHidden: false, sortRaw: "titleAZ")
func with(_ change: (inout VODCatalogQuery) -> Void) -> VODCatalogQuery {
    var q = query
    change(&q)
    return q
}

let store = VODCatalogStore()
await store.writePage((0..<total).map(movie), playlistKey: "p1", kind: .movie, generation: 1)

// The saved order
check(await store.savedLibrary(query) == nil, "nothing is saved before the first build")
let built = await store.buildLibrary(query)
check(built.count == total, "the build lists every title, got \(built.count)")
_ = await store.savedLibrary(query)  // same queue as the save, so this waits for it

// Another store on the same files is the next launch.
let next = VODCatalogStore()
let saved = await next.savedLibrary(query)
check(saved?.rowIDs == built.rowIDs, "the next launch has the last order")
check(saved?.buckets == built.buckets, "and its rail letters")
check(saved?.railLetters == ["A", "B"], "rail letters read back")
check(saved?[7].id == built[7].id, "its rows are read")
check(await next.savedLibrary(with { $0.hiddenTitleKeys = ["series|k1"] }) != nil, "a hidden show leaves the movie order alone")

for (name, other) in [
    ("sort", with { $0.sortRaw = "yearNewest" }),
    ("hidden group", with { $0.hiddenGroups = ["Kids"] }),
    ("hidden title", with { $0.hiddenTitleKeys = ["movie|k1"] }),
    ("playlist", with { $0.playlistKey = "p2" }),
    ("kind", with { $0.kind = .series }),
    ("genre", with { $0.genre = "Drama" }),
    ("Hidden view", with { $0.onlyHidden = true }),
] {
    check(await next.savedLibrary(other) == nil, "another \(name) does not get this order")
}
let kids = with { $0.genre = "Kids" }
check(await store.buildLibrary(kids).count == total / 10, "a genre builds")
check(await next.savedLibrary(kids) == nil, "a genre is not saved")
let noKids = with { $0.hiddenGroups = ["Kids"] }
let shorter = await store.buildLibrary(noKids)
_ = await store.savedLibrary(noKids)
check(await next.savedLibrary(noKids)?.rowIDs == shorter.rowIDs, "each setting keeps its own order")
check(await next.savedLibrary(query)?.count == total, "and leaves the others")

// What the main thread may wait for
check(!ends(store, holdingRows: true, within: 1) { _ = built[4_500] }, "a held row connection does hold a row read")
check(ends(store, holdingRows: false, within: 10) { _ = built[3_000] }, "a row read does not wait for a scan or a write")
check(!VODWindowList.isGone(built[3_000]), "and gets its row")

// Deleted rows: a sweep that no longer has k1000 (list position 500, the A titles come first)
let lost = 1_000
check(built[lost / 2].id == "k\(lost)", "the title is where the test looks")
await store.writePage((0..<total).filter { $0 != lost }.map(movie), playlistKey: "p1", kind: .movie, generation: 2)
check(await store.finishSweep(playlistKey: "p1", kind: .movie, generation: 2) == 1, "the sweep drops one title")
check(VODWindowList.isGone(built[lost / 2]), "a deleted row is blank")
check(ends(store, holdingRows: true, within: 10) { _ = built[lost / 2] }, "a deleted row is not read from the database again")
check(built[lost / 2 + 1].id == "k\(lost + 2)", "its neighbour is still there")
check(await VODCatalogStore().savedLibrary(query)?.count == total, "an order with one deleted title is still shown")

// Row ids are never reused
let newest = built.rowIDs.max()!
await store.deleteKind(playlistKey: "p1", kind: .movie)
check(await VODCatalogStore().savedLibrary(query) == nil, "an order for a catalog since emptied is not shown")
await store.writePage((0..<total).map(movie), playlistKey: "p1", kind: .movie, generation: 1)
let refilled = await store.buildLibrary(query)
check(refilled.rowIDs.min()! > newest, "a refilled catalog gets new row ids")
check(await VODCatalogStore().savedLibrary(query) == nil, "an order for a catalog since refilled is not shown")

// A database file made anew does reuse them, and must not take the old file's order
for suffix in ["", "-wal", "-shm"] {
    try? FileManager.default.removeItem(at: AppCacheDirectory.url.appendingPathComponent("vod-catalog.sqlite" + suffix))
}
let purged = VODCatalogStore()
await purged.writePage((0..<total).reversed().map(movie), playlistKey: "p1", kind: .movie, generation: 1)
check(await purged.savedLibrary(query) == nil, "an order saved for a purged database is not shown")

try? FileManager.default.removeItem(at: AppCacheDirectory.url)
if failures > 0 { print("\(failures) of \(checks) checks failed"); exit(1) }
print("All \(checks) VOD catalog checks passed")

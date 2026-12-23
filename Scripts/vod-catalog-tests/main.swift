import Foundation
import SQLite3

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0
func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL main.swift:\(line): \(msg)") }
}

/// One playlist: a title that has not changed must encode the same on every refresh.
enum Playlist { static let server = UUID() }

func movie(_ i: Int) -> VODDisplayItem { movie(i, plot: "") }

func movie(_ i: Int, plot: String) -> VODDisplayItem {
    VODDisplayItem(movie: VODMovie(
        id: "k\(i)", name: "\(i % 2 == 0 ? "A" : "B") title \(String(format: "%05d", i))", posterURL: nil,
        backdropURL: nil, rating: i % 9 == 0 ? "" : "\(i % 10).5", plot: plot, genre: "", releaseDate: i % 13 == 0 ? "" : "\(1950 + i % 70)", duration: "", cast: "",
        director: i == 42 ? "Zed Person" : "", imdbID: "", categoryID: "", categoryName: i % 10 == 0 ? "Kids" : "Drama", streamURL: nil,
        containerExtension: "", serverID: Playlist.server))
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

/// Runs `sql` on a connection of its own and returns every row's last column.
@discardableResult
func raw(_ sql: String) -> [String] {
    var db: OpaquePointer?
    var stmt: OpaquePointer?
    var out: [String] = []
    sqlite3_open(AppCacheDirectory.url.appendingPathComponent("vod-catalog.sqlite").path, &db)
    sqlite3_busy_timeout(db, 5_000)
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { check(false, "sql: \(String(cString: sqlite3_errmsg(db)))") }
    while sqlite3_step(stmt) == SQLITE_ROW {
        out.append(sqlite3_column_text(stmt, sqlite3_column_count(stmt) - 1).map { String(cString: $0) } ?? "")
    }
    sqlite3_finalize(stmt)
    sqlite3_close(db)
    return out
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

// Order and filters, against the same rows sorted here
let hiding = with { $0.hiddenGroups = ["Kids"]; $0.hiddenTitleKeys = ["movie|k1", "movie|k2", "series|k3"] }
let shown: [Int] = (3..<total).filter { $0 % 10 != 0 }
let expected: [VODDisplayItem] = shown.map { movie($0) }
func ids(_ list: VODWindowList) -> [String] { (0..<list.count).map { list[$0].id } }

/// Whether `a` comes before `b` in `sort`; ties go by name.
func comes(_ a: VODDisplayItem, before b: VODDisplayItem, in sort: String) -> Bool {
    let byName = a.name < b.name
    switch sort {
    case "titleZA":
        return !byName
    case "yearNewest":
        let x = Int(a.releaseYear) ?? -1, y = Int(b.releaseYear) ?? -1
        return x == y ? byName : x > y
    case "yearOldest":
        let x = Int(a.releaseYear) ?? 9_999, y = Int(b.releaseYear) ?? 9_999
        return x == y ? byName : x < y
    case "ratingHigh":
        let x = Double(a.rating) ?? -1, y = Double(b.rating) ?? -1
        return x == y ? byName : x > y
    default:
        return byName
    }
}

for sort in ["titleAZ", "titleZA", "yearNewest", "yearOldest", "ratingHigh"] {
    var q = hiding
    q.sortRaw = sort
    let got = ids(await purged.buildLibrary(q))
    let want: [String] = expected.sorted { comes($0, before: $1, in: sort) }.map { $0.id }
    check(got == want, "\(sort) lists the right titles in order")
}

// Search: part of a word, in title order, and the director too
let found = await purged.search(playlistKey: "p1", kind: .movie, query: "TLE 0001")
check(found.map { $0.id } == ["k10", "k12", "k14", "k16", "k18", "k11", "k13", "k15", "k17", "k19"],
      "search finds part of a word, in title order: \(found.map { $0.id })")
let directed = await purged.search(playlistKey: "p1", kind: .movie, query: "ed pers")
check(directed.map { $0.id } == ["k42"], "search covers the director")

// Every order is read from the list index alone
for order in ["sortKey ASC, id ASC", "sortKey DESC, id ASC", "(year IS NULL) ASC, year DESC, sortKey ASC",
              "COALESCE(ratingValue, -1.0) DESC, sortKey ASC", "(addedAt IS NULL) ASC, addedAt DESC, sortKey ASC"] {
    let plan = raw("EXPLAIN QUERY PLAN SELECT id, bucket FROM vod_title WHERE playlistKey = 'p1' AND kind = 'm' "
                   + "AND (category IS NULL OR category NOT IN ('Kids')) ORDER BY " + order)
    check(plan.contains { $0.contains("COVERING INDEX idx_vod_title_list") }, "\(order) reads titles' rows: \(plan)")
}

// A refresh rewrites only what changed
raw("CREATE TABLE rewritten (itemKey TEXT)")
raw("CREATE TRIGGER count_rewrites AFTER UPDATE OF title ON vod_title BEGIN INSERT INTO rewritten VALUES (new.itemKey); END")
let page = (0..<500).map { movie($0, plot: $0 == 7 ? "New plot" : "") }
check(await purged.writePage(page, playlistKey: "p1", kind: .movie, generation: 2) == 500, "unchanged titles count as refreshed")
check(raw("SELECT itemKey FROM rewritten") == ["k7"], "only the changed title is rewritten")
check(await purged.items(playlistKey: "p1", kind: .movie, ids: ["k7"])["k7"]?.movie?.plot == "New plot", "with its new details")
check(await purged.finishSweep(playlistKey: "p1", kind: .movie, generation: 2) == total - 500, "and the sweep keeps every title it saw")

// A library from before the list index
raw("DROP INDEX idx_vod_title_list")
raw("CREATE INDEX idx_vod_title_sort ON vod_title(playlistKey, kind, sortKey)")
check(await VODCatalogStore().buildLibrary(query).count == 500, "an older library opens")
let indexes = raw("SELECT name FROM sqlite_master WHERE type = 'index'")
check(indexes.contains("idx_vod_title_list") && !indexes.contains("idx_vod_title_sort"), "with the new index in place of the old")

try? FileManager.default.removeItem(at: AppCacheDirectory.url)
if failures > 0 { print("\(failures) of \(checks) checks failed"); exit(1) }
print("All \(checks) VOD catalog checks passed")

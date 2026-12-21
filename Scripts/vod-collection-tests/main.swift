import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0
func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL main.swift:\(line): \(msg)") }
}

/// Every fourth title is a Christmas one.
func movie(_ i: Int) -> VODDisplayItem {
    VODDisplayItem(movie: VODMovie(
        id: "k\(i)", name: "\(i % 4 == 0 ? "Christmas" : "Summer") \(1_000 + i)", posterURL: nil, backdropURL: nil,
        rating: "", plot: "", genre: "", releaseDate: "2000", duration: "", cast: "", director: "", imdbID: "",
        categoryID: "", categoryName: "Drama", streamURL: nil, containerExtension: "", serverID: UUID()))
}

/// With and without TMDB tags: the two ways the collection is matched, each its own saved list.
let tags: [Set<String>] = [[], ["1"]]
func christmas(_ store: VODCatalogStore, _ tmdbIDs: Set<String>) async -> VODWindowList {
    await store.buildCollection(playlistKey: "p1", kind: .movie, titleWords: ["christmas"], categoryWords: [],
                                strongWords: ["christmas"], tmdbIDs: tmdbIDs, hiddenGroups: [], hiddenTitleKeys: [],
                                sortRaw: "titleAZ")
}
func rowIDs(_ store: VODCatalogStore) async -> [Int64] {
    await store.buildLibrary(VODCatalogQuery(playlistKey: "p1", kind: .movie, hiddenGroups: [], hiddenTitleKeys: [],
                                             genre: nil, onlyHidden: false, sortRaw: "titleAZ")).rowIDs
}

let dir = AppCacheDirectory.url
let saved = dir.appendingPathComponent("collections")
func savedFiles() -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: saved, includingPropertiesForKeys: nil)) ?? []
}
func modified(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

let total = 200
let first = VODCatalogStore()
await first.writePage((0..<total).map(movie), playlistKey: "p1", kind: .movie, generation: 1)
let firstIDs = await rowIDs(first)
var built: [[Int64]] = []
for t in tags {
    let list = await christmas(first, t)
    check(list.count == total / 4 && list.allSatisfy { $0.name.hasPrefix("Christmas") }, "the collection is built")
    built.append(list.rowIDs)
}
check(savedFiles().count == tags.count, "each list is saved")

// Another store on the same files is the next launch: it reads the saved lists and writes none.
let old = Date(timeIntervalSince1970: 1_000_000_000)
for file in savedFiles() { try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path) }
let relaunched = VODCatalogStore()
for (t, ids) in zip(tags, built) { check(await christmas(relaunched, t).rowIDs == ids, "the next launch has the same collection") }
check(savedFiles().count == tags.count && savedFiles().allSatisfy { modified($0) == old }, "from the saved list, not built again")

// tvOS purges the database but not the saved lists; the refill ends at the same size and newest row id
for suffix in ["", "-wal", "-shm"] {
    try? FileManager.default.removeItem(at: dir.appendingPathComponent("vod-catalog.sqlite" + suffix))
}
let purged = VODCatalogStore()
await purged.writePage((0..<total).reversed().map(movie), playlistKey: "p1", kind: .movie, generation: 1)
let purgedIDs = await rowIDs(purged)
check(purgedIDs.count == firstIDs.count && purgedIDs.max() == firstIDs.max(), "same size and newest row as before the purge")
for t in tags {
    let list = await christmas(purged, t)
    check(list.count == total / 4, "every Christmas title is found again")
    let wrong = list.filter { !$0.name.hasPrefix("Christmas") }.count
    check(wrong == 0, "\(wrong) of \(list.count) titles come from the old database's list")
}

try? FileManager.default.removeItem(at: dir)
if failures > 0 { print("\(failures) of \(checks) checks failed"); exit(1) }
print("All \(checks) VOD collection checks passed")

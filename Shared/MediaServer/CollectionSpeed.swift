import Foundation

/// Keys for the collection caches in VODCatalogStore. On a TV with 133,000 movies a holiday
/// collection took about 6 s to build, most of it the title-word match, and the result only changes
/// with the catalog, so the stamp (its size and newest row) is in every key: any import misses.
enum CollectionCacheKey {
    static func stamp(playlistKey: String, kind: String, count: Int64, newest: Int64) -> String {
        "\(playlistKey)|\(kind)|\(count)|\(newest)"
    }

    /// The title-word match depends only on the catalog and the words, so a rebuild for a few more
    /// tagged titles (the request server's, which land a moment after the first build) skips it.
    static func titleMatch(stamp: String, words: [String]) -> String {
        "title|\(stamp)|" + words.map { $0.lowercased() }.sorted().joined(separator: ",")
    }

    /// Whether `key` (a built list or a title match) was made from the catalog as `stamp` says it
    /// is now. One that was not can never be read again, so it is dropped rather than kept until
    /// the cap: each holds an id per title, about a megabyte on a 133,000 movie catalog.
    static func isCurrent(_ key: String, stamp: String) -> Bool {
        key.hasPrefix("built|\(stamp)|") || key.hasPrefix("title|\(stamp)|")
    }

    /// A whole built list: every input that changes which titles show or their order.
    static func built(stamp: String, sortRaw: String, tmdbIDs: Set<String>, strongWords: [String],
                      categoryWords: [String], hiddenGroups: Set<String>, hiddenTitleKeys: Set<String>) -> String {
        [
            "built", stamp, sortRaw,
            tmdbIDs.sorted().joined(separator: ","),
            strongWords.map { $0.lowercased() }.sorted().joined(separator: ","),
            categoryWords.map { $0.lowercased() }.sorted().joined(separator: ","),
            hiddenGroups.sorted().joined(separator: "\u{1F}"),
            hiddenTitleKeys.sorted().joined(separator: "\u{1F}"),
        ].joined(separator: "|")
    }
}

/// When the in-season holiday is built in the background, so its pill or tile opens at once.
enum CollectionWarmup {
    /// After the Movies tab first has titles, so the first screens load before it.
    static let startDelay: Duration = .seconds(5)
    /// How often a running build checks that nothing started playing.
    static let pollInterval: Duration = .milliseconds(500)
    /// How often a waiting warm-up checks that playback ended.
    static let waitInterval: Duration = .seconds(2)

    /// Any screen may be showing; never alongside playback.
    static func mayBuild(playing: Bool) -> Bool { !playing }
}

/// The media server library indexed once, for badging a long list card by card as it draws. The same
/// rules as a single lookup: a TMDB id first, else a cleaned name and year that only one title has,
/// and never a title whose own TMDB id says it is another.
struct PlexCopyIndex {
    private let items: [ServerItem]
    private var byTMDB: [String: Int] = [:]
    /// "name|year" to the title's index, or -1 when two titles share it.
    private var byName: [String: Int] = [:]

    init(items: [ServerItem], clean: (String) -> String) {
        self.items = items
        for (i, item) in items.enumerated() {
            if let id = item.tmdbId, !id.isEmpty, byTMDB[id] == nil { byTMDB[id] = i }
            guard let year = item.year else { continue }
            let key = clean(item.title) + "|\(year)"
            guard let earlier = byName[key] else { byName[key] = i; continue }
            // The same title on another server is no clash: the first server's copy stands for it.
            if earlier >= 0, ServerRef.tag(of: items[earlier].ratingKey) != ServerRef.tag(of: item.ratingKey) { continue }
            byName[key] = -1
        }
    }

    func copy(tmdbId: String?, cleanTitle: String, year: Int?) -> ServerItem? {
        if let tmdbId, !tmdbId.isEmpty, let i = byTMDB[tmdbId] { return items[i] }
        guard let year, let i = byName[cleanTitle + "|\(year)"], i >= 0 else { return nil }
        let hit = items[i]
        if let tmdbId, !tmdbId.isEmpty, let theirs = hit.tmdbId, theirs != tmdbId { return nil }
        return hit
    }
}

/// Built holiday collections (row ids and rail letters, in order) on disk, so the build a TV
/// spent seconds on survives a relaunch. The key carries the catalog's size and newest row, so any
/// import makes it miss; old files are pruned, keeping the newest `filesKeep`.
final class CollectionDiskCache: @unchecked Sendable {
    /// Files kept: a few holidays, each for a sort or two.
    static let filesKeep = 24
    /// Built lists held in memory by the store.
    static let memoryKeep = 12

    let dir: URL
    private let lock = NSLock()

    init(dir: URL) { self.dir = dir }

    /// One file per key; the full key is stored inside to rule out a clash.
    static func fileName(_ key: String) -> String {
        // FNV-1a: stable across launches, unlike Hasher.
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "c" + String(h, radix: 16) + ".bin"
    }

    func read(_ key: String) -> (ids: [Int64], buckets: [UInt8])? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(Self.fileName(key))) else { return nil }
        let bytes = [UInt8](data)
        var at = 0
        func take(_ size: Int) -> UInt64? {
            guard at + size <= bytes.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<size { v |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }
            at += size
            return v
        }
        guard let keyLength = take(4), at + Int(keyLength) <= bytes.count else { return nil }
        let stored = String(decoding: bytes[at..<(at + Int(keyLength))], as: UTF8.self)
        at += Int(keyLength)
        guard stored == key, let n = take(4).map(Int.init), at + n * 9 <= bytes.count else { return nil }
        var ids: [Int64] = []
        ids.reserveCapacity(n)
        for _ in 0..<n { ids.append(Int64(bitPattern: take(8) ?? 0)) }
        let buckets = Array(bytes[at..<(at + n)])
        return (ids, buckets)
    }

    func write(_ key: String, ids: [Int64], buckets: [UInt8]) {
        guard ids.count == buckets.count else { return }
        var out = Data()
        func put(_ v: UInt64, _ size: Int) {
            for i in 0..<size { out.append(UInt8(truncatingIfNeeded: v >> (8 * UInt64(i)))) }
        }
        let keyBytes = Array(key.utf8)
        put(UInt64(keyBytes.count), 4)
        out.append(contentsOf: keyBytes)
        put(UInt64(ids.count), 4)
        for id in ids { put(UInt64(bitPattern: id), 8) }
        out.append(contentsOf: buckets)
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(Self.fileName(key))
        guard (try? out.write(to: file, options: .atomic)) != nil else { return }
        prune(keep: Self.filesKeep)
    }

    /// Keeps the `keep` newest files: older ones were built for a catalog that has since changed.
    func prune(keep: Int) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let bins = files.filter { $0.pathExtension == "bin" }
        guard bins.count > keep else { return }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        for url in bins.sorted(by: { modified($0) > modified($1) }).dropFirst(keep) {
            try? fm.removeItem(at: url)
        }
    }
}

import Foundation

// Decisions behind the For You view. Ported from the Android app (core/media/state/BadgeKind.kt,
// core/media/seerr/Brand.kt, core/media/RecentArrivals.kt).

/// Which color a status badge on a poster takes, from the words on it.
enum BadgeKind: Sendable, Equatable {
    case request, requested, downloading, available, playlist, other

    static func of(_ note: String) -> BadgeKind {
        if note == "Request" { return .request }
        if note == "Requested" { return .requested }
        if note == "In Playlist" { return .playlist }
        if note.hasPrefix("Downloading") || note.hasSuffix("%") { return .downloading }
        if SourceBadge.namesServer(note) || note.hasSuffix("Available") || note == "Ready" || note.hasPrefix("New") { return .available }
        return .other
    }
}

/// A movie studio or TV network to filter by. `id` is TMDB's.
struct Brand: Sendable, Equatable, Identifiable {
    let id: Int
    let label: String
    let isStudio: Bool

    static let studios: [Brand] = [
        (2, "Disney"), (3, "Pixar"), (420, "Marvel Studios"), (174, "Warner Bros."), (33, "Universal"),
        (4, "Paramount"), (34, "Sony Pictures"), (127928, "20th Century Studios"),
        (521, "DreamWorks Animation"), (1, "Lucasfilm"), (41077, "A24"), (1632, "Lionsgate"),
    ].map { Brand(id: $0.0, label: $0.1, isStudio: true) }

    static let networks: [Brand] = [
        (213, "Netflix"), (1024, "Prime Video"), (2739, "Disney+"), (49, "HBO"), (453, "Hulu"),
        (2552, "Apple TV+"), (4330, "Paramount+"), (3353, "Peacock"), (6, "NBC"), (16, "CBS"), (2, "ABC"),
        (19, "FOX"), (174, "AMC"), (318, "Starz"), (71, "The CW"), (4, "BBC One"),
    ].map { Brand(id: $0.0, label: $0.1, isStudio: false) }

    static func of(movies: Bool) -> [Brand] { movies ? studios : networks }

    /// The built-in studio or network called `name`, ignoring case.
    static func named(_ name: String, movies: Bool) -> Brand? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        return of(movies: movies).first { $0.label.caseInsensitiveCompare(wanted) == .orderedSame }
    }
}

/// Turns what the server added lately into one entry per movie or show.
enum RecentArrivals {
    private static let windowSec: Int64 = 30 * 24 * 60 * 60

    struct Arrival: Sendable, Equatable {
        /// The movie, or the show of an added episode.
        let ratingKey: String
        let label: String
    }

    /// Newest first. A show says "New Season" when a later season's first episode arrived.
    static func of(_ items: [ServerItem], nowSec: Int64, max: Int) -> [Arrival] {
        var order: [String] = []
        var groups: [String: [ServerItem]] = [:]
        for item in items.filter({ $0.addedAt > nowSec - windowSec }).sorted(by: { $0.addedAt > $1.addedAt }) {
            guard let key = item.type == .episode ? item.showKey : item.ratingKey else { continue }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.prefix(max).map { key in
            let group = groups[key] ?? []
            let label: String
            if group.first?.type != .episode { label = "New" }
            else if group.contains(where: { $0.episode == 1 && ($0.season ?? 0) > 1 }) { label = "New Season" }
            else if group.contains(where: { $0.episode == 1 && $0.season == 1 }) { label = "New" }
            else { label = "New Episodes" }
            return Arrival(ratingKey: key, label: label)
        }
    }
}

/// Which request server titles to suggest, and in what order.
enum Suggestions {
    /// One list from several, best first: a title named by more of the lists ranks higher, then the
    /// earlier it was named. Blocked titles and those already owned are left out.
    static func rank(_ lists: [[SeerrTitle]], owned: Set<Int>, max: Int) -> [SeerrTitle] {
        var order: [Int] = []
        var count: [Int: Int] = [:]
        var first: [Int: SeerrTitle] = [:]
        // Across the lists a place at a time, so one long list does not fill the row.
        for place in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where place < list.count {
                let title = list[place]
                if owned.contains(title.tmdbId) || title.status == .blocklisted { continue }
                if first[title.tmdbId] == nil { first[title.tmdbId] = title; order.append(title.tmdbId) }
                count[title.tmdbId, default: 0] += 1
            }
        }
        let sorted = order.enumerated().sorted { a, b in
            let ca = count[a.element] ?? 0, cb = count[b.element] ?? 0
            return ca != cb ? ca > cb : a.offset < b.offset
        }
        return sorted.prefix(max).compactMap { first[$0.element] }
    }

    /// `library` and `others` taken in turn, so both show from the start of the row.
    static func alternate<T>(_ library: [T], _ others: [T]) -> [T] {
        var out: [T] = []
        out.reserveCapacity(library.count + others.count)
        for i in 0..<Swift.max(library.count, others.count) {
            if i < library.count { out.append(library[i]) }
            if i < others.count { out.append(others[i]) }
        }
        return out
    }

    /// Where each of `othersCount` titles lands when they are merged into a library list that is
    /// already in the same order, without reading the library through: each finds its place by
    /// binary search, so a 2,600 title windowed collection is read at about a dozen places per
    /// title added. `compare(libraryIndex, otherIndex)` orders a library title against an added
    /// one (negative: the library title first). Ties keep the library's title first.
    static func mergePlaces(libraryCount: Int, othersCount: Int,
                            compare: (_ library: Int, _ other: Int) -> Int) -> MergedOrder {
        var finalAt: [Int] = []
        finalAt.reserveCapacity(othersCount)
        var low = 0
        for k in 0..<othersCount {
            var lo = low, hi = libraryCount
            while lo < hi {
                let mid = (lo + hi) / 2
                if compare(mid, k) <= 0 { lo = mid + 1 } else { hi = mid }
            }
            low = lo
            finalAt.append(lo + k)
        }
        return MergedOrder(libraryCount: libraryCount, finalAt: finalAt)
    }
}

/// A library list and some added titles as one list: `finalAt[k]` is where the k-th added title
/// sits, strictly increasing.
struct MergedOrder: Sendable, Equatable {
    let libraryCount: Int
    let finalAt: [Int]

    var count: Int { libraryCount + finalAt.count }

    enum Place: Equatable { case library(Int), other(Int) }

    /// What sits at `index` of the merged list.
    func place(_ index: Int) -> Place {
        var lo = 0, hi = finalAt.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if finalAt[mid] < index { lo = mid + 1 } else { hi = mid }
        }
        if lo < finalAt.count && finalAt[lo] == index { return .other(lo) }
        return .library(index - lo)
    }
}

/// What a grid title is put in order by, the same for a playlist title and a request server card,
/// so either can sit among the other. `sortKey` is the catalog's folded title.
struct MediaSortFacts: Sendable, Equatable {
    let sortKey: String
    let year: Int?
    let rating: Double?
    let addedAt: Double?

    /// The catalog's order for each sort (`MoviesSortOrder` raw values): negative when `a` goes
    /// first. Keys compare as bytes, like the catalog's SQL; unknown years and add times go last.
    static func compare(_ a: MediaSortFacts, _ b: MediaSortFacts, sortRaw: String) -> Int {
        func key() -> Int {
            if a.sortKey == b.sortKey { return 0 }
            return a.sortKey.utf8.lexicographicallyPrecedes(b.sortKey.utf8) ? -1 : 1
        }
        func nilLast<T: Comparable>(_ x: T?, _ y: T?, descending: Bool) -> Int {
            switch (x, y) {
            case (nil, nil): return 0
            case (nil, _): return 1
            case (_, nil): return -1
            case let (x?, y?): return x == y ? 0 : ((descending ? x > y : x < y) ? -1 : 1)
            }
        }
        func then(_ first: Int) -> Int { first != 0 ? first : key() }
        switch sortRaw {
        case "titleZA": return -key()
        case "yearNewest": return then(nilLast(a.year, b.year, descending: true))
        case "yearOldest": return then(nilLast(a.year, b.year, descending: false))
        case "ratingHigh":
            let x = a.rating ?? -1, y = b.rating ?? -1
            return then(x == y ? 0 : (x > y ? -1 : 1))
        case "recentlyAdded": return then(nilLast(a.addedAt, b.addedAt, descending: true))
        default: return key()
        }
    }
}

/// Which request server titles join a list of playlist titles: those it does not already have.
enum RequestableResults {
    /// Indexes into `found` to add after `owned`: a title with the same key and year is already
    /// there, and with no year on the added side the key alone counts.
    static func kept(owned: [(key: String, year: Int?)], found: [(key: String, year: Int?)]) -> [Int] {
        guard !found.isEmpty else { return [] }
        var have = Set<String>()
        for item in owned {
            have.insert("\(item.key)|\(item.year.map(String.init) ?? "")")
            have.insert(item.key)
        }
        return found.indices.filter { i in
            let card = found[i]
            let same = have.contains("\(card.key)|\(card.year.map(String.init) ?? "")")
                || (card.year == nil && have.contains(card.key))
            return !same
        }
    }
}

/// The Browse view's words, the same in every AerioTV app.
enum BrowseCopy {
    /// The holiday in season beside the tabs: a shortcut into Library, never a selected tab.
    static func seasonShortcut(emoji: String, label: String, on: Bool = false) -> String {
        "\(emoji) \(label) \(SeasonShortcut.mark(on: on))"
    }
    static let browseBy = "Browse by"
    static let thisSeason = "This season"
    /// The last entry of Browse by while something is picked.
    static let clear = "Clear, show the whole library"
    static let collections = "Collections"
    static func brandsTitle(movies: Bool) -> String { movies ? "Studios" : "Networks" }
    /// "Christmas 48" on the chip of a picked collection; the label alone while it is still counting.
    static func chip(_ label: String, count: Int?) -> String { count.map { "\(label) \($0)" } ?? label }
    /// "Disney  48" on the chip of a picked collection, studio or network, as Android spaces it.
    static func pickChip(_ label: String, count: Int?) -> String { count.map { "\(label)  \($0)" } ?? label }
}

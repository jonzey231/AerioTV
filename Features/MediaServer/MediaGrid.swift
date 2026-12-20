import Foundation

/// Request server titles as cards in the playlist's grids: a collection, a studio or network, or
/// search results. A card is a playlist-shaped title with an id the playlist never uses, so it
/// draws like any other poster and sorts with them; pressing one opens the request page.
@MainActor enum RequestCards {
    nonisolated private static let prefix = "request:"
    /// Stands in for a playlist; no playlist has it.
    nonisolated static let serverID = UUID(uuidString: "5EE77000-0000-4000-8000-000000000001")!

    nonisolated static func isCard(_ item: VODDisplayItem) -> Bool { item.id.hasPrefix(prefix) }

    /// The titles behind the cards made here, by card id.
    private static var titles: [String: SeerrTitle] = [:]

    /// The request server title a card stands for.
    static func title(of item: VODDisplayItem) -> SeerrTitle? { titles[item.id] }

    static func card(_ title: SeerrTitle) -> VODDisplayItem {
        let id = prefix + title.id
        if titles.count > 2_000 { titles.removeAll() }
        titles[id] = title
        let poster = MediaServerManager.shared.posterURL(tmdbPath: title.posterPath)
        let rating = title.rating.map { String(format: "%.1f", $0) } ?? ""
        let year = title.year.map(String.init) ?? ""
        if title.isMovie {
            var movie = VODMovie(
                id: id, name: title.title, posterURL: poster, backdropURL: nil,
                rating: rating, plot: title.overview ?? "", genre: "", releaseDate: year, duration: "",
                cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
                streamURL: nil, containerExtension: "", serverID: serverID)
            movie.tmdbID = String(title.tmdbId)
            return VODDisplayItem(movie: movie)
        }
        var show = VODSeries(
            id: id, name: title.title, posterURL: poster, backdropURL: nil,
            rating: rating, plot: title.overview ?? "", genre: "", releaseDate: year,
            cast: "", director: "", categoryID: "", categoryName: "",
            serverID: serverID, seasons: [], episodeCount: 0)
        show.tmdbID = String(title.tmdbId)
        return VODDisplayItem(series: show)
    }

    static func cards(_ titles: [SeerrTitle]) -> [VODDisplayItem] { titles.map(card) }

    /// The note on a card's poster: where it can already be watched, how its request stands, or
    /// "Request".
    static func note(_ title: SeerrTitle) -> String {
        let m = MediaServerManager.shared
        if let tag = m.downloadTag(isMovie: title.isMovie, title: title.title, year: title.year, tmdbId: title.tmdbId) {
            return tag
        }
        let onServer = m.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) != nil
        if title.status == .partiallyAvailable { return SourceBadge.partPlex }
        let available = title.status == .available
        return SourceBadge.of(onPlex: onServer || available, inPlaylist: false)
            ?? DiscoverBadge.of(status: title.status, download: title.download) ?? DetailCopy.request
    }

    /// The facts a grid title is put in order by.
    nonisolated static func facts(_ item: VODDisplayItem) -> MediaSortFacts {
        MediaSortFacts(sortKey: VODCatalogStore.sortKey(for: item.name),
                       year: Int(item.releaseYear),
                       rating: Double(item.rating),
                       addedAt: item.addedAt?.timeIntervalSince1970)
    }

    /// `items` in the chosen order (`MoviesSortOrder` raw value).
    nonisolated static func sorted(_ items: [VODDisplayItem], sortRaw: String) -> [VODDisplayItem] {
        let keyed = items.map { ($0, facts($0)) }
        return keyed.sorted { MediaSortFacts.compare($0.1, $1.1, sortRaw: sortRaw) < 0 }.map(\.0)
    }

    /// Request server titles the playlist list `owned` does not already show (same title and year).
    nonisolated static func extras(owned: [VODDisplayItem], found: [VODDisplayItem]) -> [VODDisplayItem] {
        let have = owned.map { (key: VODCatalogStore.sortKey(for: $0.displayName), year: Int($0.releaseYear)) }
        let wanted = found.map { (key: VODCatalogStore.sortKey(for: $0.displayName), year: Int($0.releaseYear)) }
        return RequestableResults.kept(owned: have, found: wanted).map { found[$0] }
    }
}

/// Titles only Plex has, as tiles in the playlist's grids (Android's server rows in the catalog):
/// one tile per title, sorted with the rest, drawn through Plex and opening the Plex page. A tile
/// is a stand-in item (`MoviesHeroPage.plexStandIn`), so `VODPosterCard` loads its art from Plex
/// with Plex's headers.
@MainActor enum PlexCards {
    nonisolated private static let prefix = "plexlib:"

    nonisolated static func isCard(_ item: VODDisplayItem) -> Bool { item.id.hasPrefix(prefix) }

    /// The Plex titles behind the tiles made here, by tile id.
    private static var items: [String: ServerItem] = [:]

    /// The Plex title a tile stands for.
    static func item(of card: VODDisplayItem) -> ServerItem? { items[card.id] }

    static func card(_ item: ServerItem) -> VODDisplayItem {
        let id = prefix + item.ratingKey
        if items.count > 20_000 { items.removeAll() }
        items[id] = item
        let poster = MediaServerManager.shared.plexPoster(item.thumb, width: 300)
        let year = item.year.map(String.init) ?? ""
        let added = item.addedAt > 0 ? Date(timeIntervalSince1970: TimeInterval(item.addedAt)) : nil
        if item.type == .show {
            var show = VODSeries(
                id: id, name: item.title, posterURL: poster, backdropURL: nil,
                rating: "", plot: item.summary ?? "", genre: "", releaseDate: year,
                cast: "", director: "", categoryID: "", categoryName: "",
                serverID: MoviesHeroPage.plexStandIn, seasons: [], episodeCount: 0)
            show.tmdbID = item.tmdbId ?? ""
            show.addedAt = added
            return VODDisplayItem(series: show)
        }
        var movie = VODMovie(
            id: id, name: item.title, posterURL: poster, backdropURL: nil,
            rating: "", plot: item.summary ?? "", genre: "", releaseDate: year, duration: "",
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: nil, containerExtension: "", serverID: MoviesHeroPage.plexStandIn)
        movie.tmdbID = item.tmdbId ?? ""
        movie.addedAt = added
        return VODDisplayItem(movie: movie)
    }

    static func cards(_ items: [ServerItem]) -> [VODDisplayItem] { items.map(card) }
}

/// A grid's list: a playlist list (the windowed catalog, or search results) with added titles in
/// their sorted places. Reading a title reads only that title.
final class MediaGridList: RandomAccessCollection, Equatable, @unchecked Sendable {
    typealias Element = VODDisplayItem
    typealias Index = Int

    /// The playlist list, kept so a merge built for an older one is not shown with a newer one.
    let base: AnyObject?
    private let libraryAt: (Int) -> VODDisplayItem
    private let others: [VODDisplayItem]
    private let order: MergedOrder
    /// The library's rail letters, when it is the windowed catalog.
    private let libraryBuckets: [UInt8]?

    private init(base: AnyObject?, libraryCount: Int, libraryAt: @escaping (Int) -> VODDisplayItem,
                 others: [VODDisplayItem], order: MergedOrder, libraryBuckets: [UInt8]? = nil) {
        self.base = base
        self.libraryAt = libraryAt
        self.others = others
        self.order = order
        self.libraryBuckets = libraryBuckets
    }

    convenience init(_ library: VODWindowList) {
        self.init(base: library, libraryCount: library.count, libraryAt: { library[$0] }, others: [],
                  order: MergedOrder(libraryCount: library.count, finalAt: []), libraryBuckets: library.buckets)
    }

    /// The alphabet rail's first anchor per letter, over the merged order: the library's letters
    /// come from its buckets and the added titles' from their names, so no row is read.
    lazy var firstAnchorByLetter: [String: String] = {
        guard let buckets = libraryBuckets else { return [:] }
        var out: [String: String] = [:]
        var k = 0
        for position in 0..<order.count {
            let letter: String
            if k < order.finalAt.count && order.finalAt[k] == position {
                letter = AlphabetRail.bucket(for: others[k].name)
                k += 1
            } else {
                let at = position - k
                guard at < buckets.count else { continue }
                letter = String(UnicodeScalar(buckets[at]))
            }
            if out[letter] == nil { out[letter] = VODWindowList.anchorID(position) }
        }
        return out
    }()

    /// Letters the rail offers.
    var railLetters: Set<String> { Set(firstAnchorByLetter.keys) }

    convenience init(_ items: [VODDisplayItem]) {
        self.init(base: nil, libraryCount: items.count, libraryAt: { items[$0] }, others: [],
                  order: MergedOrder(libraryCount: items.count, finalAt: []))
    }

    static let empty = MediaGridList([VODDisplayItem]())

    /// `library` (already in `sortRaw` order) with `others` mixed into that order. Each added
    /// title finds its place by binary search, so the windowed library is read at about a dozen
    /// places per title: call it off the main thread.
    static func merged(_ library: VODWindowList, others: [VODDisplayItem], sortRaw: String) -> MediaGridList {
        guard !others.isEmpty else { return MediaGridList(library) }
        let sorted = RequestCards.sorted(others, sortRaw: sortRaw)
        let added = sorted.map(RequestCards.facts)
        let order = Suggestions.mergePlaces(libraryCount: library.count, othersCount: sorted.count) { l, o in
            MediaSortFacts.compare(RequestCards.facts(library[l]), added[o], sortRaw: sortRaw)
        }
        return MediaGridList(base: library, libraryCount: library.count, libraryAt: { library[$0] },
                             others: sorted, order: order, libraryBuckets: library.buckets)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { order.count }

    subscript(position: Int) -> VODDisplayItem {
        switch order.place(position) {
        case .library(let at): return libraryAt(at)
        case .other(let at): return others[at]
        }
    }

    static func == (lhs: MediaGridList, rhs: MediaGridList) -> Bool { lhs === rhs }
}

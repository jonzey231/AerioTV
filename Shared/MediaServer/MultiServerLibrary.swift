import Foundation

// The libraries of every server set up, read together and shown as one. Foundation only, so
// Scripts/media-server-tests runs all of it. The rules are the Android app's
// (core/media/MediaServerLibrary.kt): servers are asked at once, one that does not answer keeps
// what it had, and a title on several of them is one entry.

/// What one server's chosen libraries hold.
struct ServerRows: Sendable, Equatable {
    let tag: String
    let libraries: [ServerLibrary]
    let movies: [ServerItem]
    let shows: [ServerItem]
    /// False when the read broke off part way.
    var complete = true

    /// A read that broke off before any title came says nothing about what the server holds.
    var saysNothing: Bool { !complete && movies.isEmpty && shows.isEmpty }
}

struct MultiServerLibrary: Sendable, Equatable {
    /// In the order servers are offered.
    private(set) var servers: [ServerRows] = []
    /// Every title once. With one server, its lists exactly as it sent them.
    private(set) var movies: [ServerItem] = []
    private(set) var shows: [ServerItem] = []

    /// Takes one server's answer, touching only that server's rows. A read that broke off never
    /// replaces an earlier one, and one without a single title is not taken at all: it would show
    /// as a server with nothing on it. Returns whether anything changed.
    @discardableResult
    mutating func take(_ rows: ServerRows) -> Bool {
        if rows.saysNothing { return false }
        if let at = servers.firstIndex(where: { $0.tag == rows.tag }) {
            if !rows.complete || servers[at] == rows { return false }
            servers[at] = rows
        } else {
            servers.append(rows)
            servers.sort { ServerRef.tagPrecedes($0.tag, $1.tag) }
        }
        combine()
        return true
    }

    /// Drops the rows of servers no longer set up. Returns whether any went.
    @discardableResult
    mutating func keepOnly(_ tags: Set<String>) -> Bool {
        let kept = servers.filter { tags.contains($0.tag) }
        guard kept.count != servers.count else { return false }
        servers = kept
        combine()
        return true
    }

    private mutating func combine() {
        movies = Self.once(servers.map(\.movies))
        shows = Self.once(servers.map(\.shows))
    }

    /// One entry per TMDB id, from the first server that has it. One server's list is left alone.
    private static func once(_ lists: [[ServerItem]]) -> [ServerItem] {
        guard lists.count > 1 else { return lists.first ?? [] }
        var seen = Set<String>()
        var out: [ServerItem] = []
        for list in lists {
            // A server listing one title twice (two editions) keeps both, as it does alone.
            let earlier = seen
            for item in list {
                guard let id = item.tmdbId, !id.isEmpty else { out.append(item); continue }
                if earlier.contains(id) { continue }
                seen.insert(id)
                out.append(item)
            }
        }
        return out
    }

    /// Every server's copy of the title `key`, one per server, in the order servers are offered.
    /// The title itself is always its own server's copy.
    func copies(of key: String, isMovie: Bool) -> [ServerItem] {
        guard let mine = find(key, isMovie: isMovie) else { return [] }
        let own = ServerRef.tag(of: key)
        guard servers.count > 1, let id = mine.tmdbId, !id.isEmpty else { return [mine] }
        return servers.compactMap { rows in
            if rows.tag == own { return mine }
            return (isMovie ? rows.movies : rows.shows).first { $0.tmdbId == id }
        }
    }

    /// The copies other servers have of the title `key`.
    func others(of key: String, isMovie: Bool) -> [ServerItem] {
        servers.count > 1 ? copies(of: key, isMovie: isMovie).filter { $0.ratingKey != key } : []
    }

    /// The Continue Watching entries that stand for the title `key`: one for each server's copy,
    /// with when that copy was last watched (`lastViewedAt` for the title's own).
    func continueCopies(of key: String, isMovie: Bool, lastViewedAt: Int64, onDeck: [String: [ServerItem]]) -> [(id: String, lastViewedAt: Int64)] {
        func id(_ key: String) -> String { isMovie ? ContinueHide.movieKey(key) : ContinueHide.showKey(key) }
        return [(id(key), lastViewedAt)] + others(of: key, isMovie: isMovie).map { copy in
            let episodes = isMovie ? [] : (onDeck[ServerRef.tag(of: copy.ratingKey)] ?? []).filter { $0.showKey == copy.ratingKey }
            return (id(copy.ratingKey), episodes.map(\.lastViewedAt).reduce(copy.lastViewedAt, max))
        }
    }

    /// The title `key` as its own server has it.
    func find(_ key: String, isMovie: Bool) -> ServerItem? {
        guard let rows = servers.first(where: { $0.tag == ServerRef.tag(of: key) }) else { return nil }
        return (isMovie ? rows.movies : rows.shows).first { $0.ratingKey == key }
    }

    /// "movie:603" to when any server last saw it watched, in ms, on top of `known`.
    func watchIndex(over known: [String: Int64]) -> [String: Int64] {
        var map = known
        for rows in servers {
            for (list, isMovie) in [(rows.movies, true), (rows.shows, false)] {
                for item in list {
                    guard let id = item.tmdbId.flatMap(Int.init) else { continue }
                    let key = requestKey(tmdbId: id, isMovie: isMovie)
                    map[key] = max(map[key] ?? 0, item.lastViewedAt * 1000)
                }
            }
        }
        return map
    }

    /// What the servers added lately (`added` by tag), as the movie or show to open, newest first.
    /// A title added on two servers is listed once.
    func arrivals(_ added: [String: [ServerItem]], movies: Bool, nowSec: Int64, max: Int) -> [(item: ServerItem, label: String)] {
        let all = added.keys.sorted(by: ServerRef.tagPrecedes).flatMap { added[$0] ?? [] }
        var seen = Set<String>()
        return RecentArrivals.of(all, nowSec: nowSec, max: max).compactMap { arrival in
            guard let item = find(arrival.ratingKey, isMovie: movies) else { return nil }
            if servers.count > 1, let id = item.tmdbId, !id.isEmpty, !seen.insert(id).inserted { return nil }
            return (item, arrival.label)
        }
    }

    /// The titles the servers added lately (`added` by tag) as one row. One server's list stays as it
    /// sent it; from several the newest comes first, and a title added on two of them is listed once.
    static func recents(_ added: [String: [ServerItem]]) -> [ServerItem] {
        let lists = added.keys.sorted(by: ServerRef.tagPrecedes).compactMap { added[$0] }.filter { !$0.isEmpty }
        guard lists.count > 1 else { return lists.first ?? [] }
        var seen = Set<String>()
        return lists.flatMap { $0 }.enumerated()
            .sorted { $0.element.addedAt != $1.element.addedAt ? $0.element.addedAt > $1.element.addedAt : $0.offset < $1.offset }
            .map(\.element)
            .filter { item in
                let id = item.tmdbId.flatMap { $0.isEmpty ? nil : "tmdb:\($0)" } ?? item.ratingKey
                return seen.insert("\(item.type.rawValue)|\(id)").inserted
            }
    }

    /// The copy of a movie watched last on any server, which says where to resume. A copy of
    /// another length says nothing about this one.
    func lastWatched(movie key: String) -> ServerItem? {
        guard let mine = find(key, isMovie: true) else { return nil }
        return others(of: key, isMovie: true)
            .filter { WatchRules.sameLength(playingMs: mine.durationMs, serverMs: $0.durationMs) }
            .reduce(mine) { $1.lastViewedAt > $0.lastViewedAt ? $1 : $0 }
    }
}

/// Reads from the servers. Each server's own calls come in turn; the servers are asked side by side.
enum ServerLibraryReader {
    static let pageSize = 200

    /// Does `work` to its end, also when whoever asked is cancelled: the page that wanted the
    /// library may go away while it is read, and that must not break the read off.
    @MainActor
    static func toTheEnd(_ work: @escaping @MainActor () async -> Void) async {
        await Task { await work() }.value
    }

    /// Asks every server the same thing at once, reaching it first when needed, and hands over each
    /// answer as it comes: a server that is slow or silent holds up none of the others.
    @MainActor
    static func each<T: Sendable>(_ tags: [String], session: @escaping @MainActor @Sendable (String) async -> TaggedSession?,
                                  _ question: @escaping @Sendable (TaggedSession) async -> T?,
                                  take: (String, T) -> Void) async {
        await withTaskGroup(of: (String, T?).self) { group in
            for tag in tags {
                group.addTask {
                    guard let server = await session(tag) else { return (tag, nil) }
                    return (tag, await question(server))
                }
            }
            for await (tag, answer) in group {
                if let answer { take(tag, answer) }
            }
        }
    }

    /// Nil when the server does not answer with its list of libraries, which `known` is given first.
    static func read(_ server: TaggedSession, known: @Sendable ([ServerLibrary]) async -> Void = { _ in }) async -> ServerRows? {
        guard let libraries = await server.libraries() else { return nil }
        await known(libraries)
        var movies: [ServerItem] = []
        var shows: [ServerItem] = []
        // A title added or removed while the pages are read shifts the rest by one: one may come twice.
        var seen = Set<String>()
        var complete = true
        for library in chosen(libraries, server) {
            var start = 0
            while true {
                guard let page = await server.libraryPage(library.key, start: start, size: pageSize) else { complete = false; break }
                if library.type == .movie {
                    movies += page.items.filter { $0.type == .movie && seen.insert($0.ratingKey).inserted }
                } else {
                    shows += page.items.filter { $0.type == .show && seen.insert($0.ratingKey).inserted }
                }
                start += pageSize
                if start >= page.totalSize || page.items.isEmpty { break }
            }
        }
        return ServerRows(tag: server.tag, libraries: libraries, movies: movies, shows: shows, complete: complete)
    }

    /// The libraries shown from a server: the ones chosen, or all of them.
    static func chosen(_ libraries: [ServerLibrary], _ server: TaggedSession) -> [ServerLibrary] {
        guard let keys = server.libraryKeys else { return libraries }
        return libraries.filter { keys.contains($0.key) }
    }

    /// What the chosen ones of `libraries` recently got, as the server lists it.
    static func recent(_ server: TaggedSession, libraries: [ServerLibrary]) async -> [ServerItem] {
        var out: [ServerItem] = []
        for library in chosen(libraries, server) { out += await server.recentlyAdded(libraryKey: library.key) ?? [] }
        return out
    }

    /// The movies, or the episodes, the server recently added to its chosen libraries.
    static func arrivals(_ server: TaggedSession, movies: Bool) async -> [ServerItem]? {
        guard let libraries = await server.libraries() else { return nil }
        var out: [ServerItem] = []
        for library in chosen(libraries, server) where library.type == (movies ? .movie : .show) {
            out += (movies ? await server.recentlyAdded(libraryKey: library.key)
                           : await server.recentEpisodes(libraryKey: library.key)) ?? []
        }
        return out
    }
}

/// One Continue Watching entry from a media server: a partly watched movie, or the show an episode belongs to.
struct PlexContinueEntry: Identifiable, Equatable, Sendable {
    /// The movie or episode to resume.
    let item: ServerItem
    var isShow: Bool { item.type == .episode }
    var id: String { isShow ? ContinueHide.showKey(item.showKey ?? item.ratingKey) : ContinueHide.movieKey(item.ratingKey) }
    var title: String { isShow ? (item.showTitle ?? item.title) : item.title }
    var thumb: String? { isShow ? (item.showThumb ?? item.thumb) : item.thumb }
    var subtitle: String? {
        guard isShow else { return nil }
        if let s = item.season, let e = item.episode { return "S\(s) E\(e)" }
        return item.title
    }
    var progress: Double {
        guard item.durationMs > 0 else { return 0 }
        return min(1, max(0, Double(item.viewOffsetMs) / Double(item.durationMs)))
    }
}

/// Continue Watching from every server, most recently watched first.
enum ServerContinue {
    /// An entry Continue Watching holds from this app: when it was watched, and the episode for a show.
    struct Here: Sendable, Equatable {
        let watchedAtMs: Int64
        var season = 0
        var episode = 0
    }

    /// A play here reaches the server moments later, and clocks differ: only this much newer is another play.
    static let newerByMs: Int64 = 120_000

    /// Whether a server's entry takes the place of this app's for the same title: watched elsewhere
    /// since and, for a show, another episode. `lastViewedSec` is when the server last saw the title.
    static func replaces(_ entry: PlexContinueEntry, lastViewedSec: Int64, here: Here) -> Bool {
        guard lastViewedSec * 1000 > here.watchedAtMs + newerByMs else { return false }
        return !entry.isShow || entry.item.season != here.season || entry.item.episode != here.episode
    }

    static func entries(_ library: MultiServerLibrary, onDeck: [String: [ServerItem]],
                        isVisible: (PlexContinueEntry) -> Bool) -> [PlexContinueEntry] {
        var entries: [String: PlexContinueEntry] = [:]
        func add(_ item: ServerItem) {
            let entry = PlexContinueEntry(item: item)
            if let old = entries[entry.id], old.item.lastViewedAt >= item.lastViewedAt { return }
            entries[entry.id] = entry
        }
        // Partly watched movies come with the library; episodes come from On Deck.
        for rows in library.servers {
            for m in rows.movies where m.viewOffsetMs > 0 && m.viewCount == 0 { add(m) }
        }
        // On Deck also holds the next unwatched episode of a show being watched, so the show stays on the row.
        for tag in onDeck.keys.sorted() { for item in onDeck[tag] ?? [] { add(item) } }
        let row = entries.values.filter(isVisible).sorted {
            if $0.item.lastViewedAt != $1.item.lastViewedAt { return $0.item.lastViewedAt > $1.item.lastViewedAt }
            return $0.id < $1.id
        }
        guard library.servers.count > 1 else { return row }
        // A title being watched on two servers is one card: the copy watched last.
        var seen = Set<String>()
        return row.filter { entry in
            guard let id = tmdbId(entry, library) else { return true }
            return seen.insert("\(entry.isShow)|\(id)").inserted
        }
    }

    private static func tmdbId(_ entry: PlexContinueEntry, _ library: MultiServerLibrary) -> String? {
        let key = entry.isShow ? entry.item.showKey ?? "" : entry.item.ratingKey
        guard let id = library.find(key, isMovie: !entry.isShow)?.tmdbId, !id.isEmpty else { return nil }
        return id
    }
}

/// The servers' episodes of one show by season and number, for the marks and resume points of a
/// playlist copy.
enum EpisodeMarks {
    static func key(season: Int, episode: Int) -> String { "\(season)|\(episode)" }

    /// Each server's copy of one episode, in the servers' order. A number a server lists twice says nothing sure.
    static func copies(_ lists: [[ServerItem]], season: Int, episode: Int) -> [SeasonCopy] {
        lists.compactMap { list in
            let hits = list.filter { $0.season == season && $0.episode == episode }
            guard hits.count == 1 else { return nil }
            return SeasonCopy(key: hits[0].ratingKey, durationMs: hits[0].durationMs,
                              positionMs: hits[0].viewOffsetMs, watched: hits[0].viewCount > 0)
        }
    }

    /// The copy watched last of each episode. A number a server lists twice says nothing sure.
    static func latest(_ lists: [[ServerItem]]) -> [String: ServerItem] {
        var out: [String: ServerItem] = [:]
        for list in lists {
            let byNumber = Dictionary(grouping: list) { key(season: $0.season ?? -1, episode: $0.episode ?? -1) }
            for (number, hits) in byNumber where hits.count == 1 {
                if let old = out[number], old.lastViewedAt >= hits[0].lastViewedAt { continue }
                out[number] = hits[0]
            }
        }
        return out
    }
}

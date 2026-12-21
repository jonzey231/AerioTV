// Several media servers at once: global keys, the names shown, one library from many, and Continue
// Watching across them. The rules are the Android app's (MultiServerTest, ServerNamingTest).

import Foundation

/// A made-up media server that answers from memory and keeps what it was asked and told.
final class FakeServer: MediaServerSession, @unchecked Sendable {
    let kind: ServerKind
    let serverId: String
    let libraryKeys: [String]?
    let route = ServerRoute.local
    let serverHasPass = true
    let baseURL: String
    let playbackHeaders: [String: String]

    private let lock = NSLock()
    private var log: [String] = []
    private var silent = false
    private var shelves: [String: [ServerItem]]
    private var shows: [String: [ServerItem]] = [:]
    private var deck: [ServerItem] = []
    private var marked: [ServerItem] = []
    /// Waits here before each answer.
    let delay: @Sendable (String) async -> Void

    init(_ kind: ServerKind = .plex, id: String = "srv", libraryKeys: [String]? = nil, movies: [ServerItem] = [],
         shows: [ServerItem] = [], episodes: [String: [ServerItem]] = [:], onDeck: [ServerItem] = [],
         favorites: [ServerItem] = [], delay: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.kind = kind
        serverId = id
        self.libraryKeys = libraryKeys
        baseURL = "http://\(id).test:8096"
        playbackHeaders = ["X-Token": "token-\(id)"]
        shelves = ["m": movies, "s": shows]
        self.shows = episodes
        deck = onDeck
        marked = favorites
        self.delay = delay
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var calls: [String] { locked { log } }
    func clearCalls() { locked { log = [] } }
    /// Stops (or starts) answering.
    func setSilent(_ on: Bool) { locked { silent = on } }
    func setMovies(_ items: [ServerItem]) { locked { shelves["m"] = items } }

    private func ask<T>(_ call: String, _ answer: @Sendable () -> T) async -> T? {
        await delay(call)
        return locked { log.append(call); return silent ? nil : answer() }
    }

    func libraries() async -> [ServerLibrary]? {
        await ask("libraries") { [ServerLibrary(key: "m", title: "Movies", type: .movie), ServerLibrary(key: "s", title: "Shows", type: .show)] }
    }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? {
        await ask("page \(key) \(start)") { [self] in
            let all = shelves[key] ?? []
            return ServerPage(items: Array(all.dropFirst(start).prefix(size)), totalSize: all.count)
        }
    }
    func item(_ ratingKey: String) async -> ServerItem? {
        await ask("item \(ratingKey)") { [self] in shelves["m"]?.first { $0.ratingKey == ratingKey } } ?? nil
    }
    func episodes(showKey: String) async -> [ServerItem]? { await ask("episodes \(showKey)") { [self] in shows[showKey] ?? [] } }
    func onDeck() async -> [ServerItem]? { await ask("onDeck") { [self] in deck } }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? { await ask("recent \(libraryKey)") { [self] in shelves[libraryKey] ?? [] } }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? {
        await ask("recentEpisodes \(libraryKey)") { [self] in shows.keys.sorted().flatMap { shows[$0] ?? [] } }
    }
    func introMarker(_ ratingKey: String) async -> IntroMarker? { await ask("intro \(ratingKey)") { IntroMarker(startMs: 1, endMs: 2) } }
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        await ask("\(state) \(ratingKey) \(positionMs)") { true } ?? false
    }
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool {
        await ask("\(watched ? "watched" : "unwatched") \(ratingKey)") { true } ?? false
    }
    func favorites() async -> [ServerItem]? { await ask("favorites") { [self] in marked } }
    func setFavorite(_ ratingKey: String, on: Bool) async -> Bool { await ask("favorite \(ratingKey) \(on)") { true } ?? false }
    func playbackURL(partKey: String) -> URL? { URL(string: baseURL + partKey) }
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? { URL(string: "\(baseURL)/t/\(ratingKey)") }
    func posterURL(thumb: String, width: Int) -> URL? { URL(string: baseURL + thumb) }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? { cannotPlayHere ? .useTranscode : nil }
}

func aMovie(_ key: String, tmdb: String? = nil, minutes: Int64 = 100, offset: Int64 = 0, views: Int = 0, seen: Int64 = 0,
           added: Int64 = 0, title: String? = nil, year: Int? = nil) -> ServerItem {
    ServerItem(ratingKey: key, type: .movie, title: title ?? "Movie \(key)", year: year, thumb: "/thumb/\(key)", summary: nil, partKey: nil,
               season: nil, episode: nil, tmdbId: tmdb, durationMs: minutes * 60_000, viewOffsetMs: offset, viewCount: views,
               lastViewedAt: seen, addedAt: added)
}
func aShow(_ key: String, tmdb: String? = nil, seen: Int64 = 0) -> ServerItem {
    ServerItem(ratingKey: key, type: .show, title: "Show \(key)", year: nil, thumb: nil, summary: nil, partKey: nil,
               season: nil, episode: nil, tmdbId: tmdb, lastViewedAt: seen)
}
func anEpisode(_ key: String, of show: String, _ season: Int, _ number: Int, minutes: Int64 = 40, offset: Int64 = 0, views: Int = 0,
             seen: Int64 = 0, added: Int64 = 0) -> ServerItem {
    ServerItem(ratingKey: key, type: .episode, title: "Episode \(key)", year: nil, thumb: nil, summary: nil, partKey: nil,
               season: season, episode: number, durationMs: minutes * 60_000, viewOffsetMs: offset, viewCount: views,
               lastViewedAt: seen, addedAt: added, showKey: show, showTitle: "Show \(show)", showThumb: "/show/\(show)")
}

/// The library a set of servers gives once each has been read.
func libraryOf(_ servers: [FakeServer]) async -> MultiServerLibrary {
    var library = MultiServerLibrary()
    for server in servers {
        if let rows = await ServerLibraryReader.read(TaggedSession(server)) { library.take(rows) }
    }
    return library
}

@MainActor func multiServerTests() async {
    // MARK: Global keys

    eq(ServerRef.global(tag: ServerRef.plexTag, "603"), "603", "a Plex key stays exactly as it is stored")
    eq(ServerRef.global(tag: "emby-a1", "603"), "emby-a1:603", "another server's key carries its tag")
    eq(ServerRef.tag(of: "603"), "plex", "a bare key is Plex's")
    eq(ServerRef.tag(of: "emby-a1:603"), "emby-a1", "the tag of a key")
    eq(ServerRef.local("603"), "603", "a Plex key inside is itself")
    eq(ServerRef.local("emby-a1:6:3"), "6:3", "only the first colon parts the tag")
    eq(ServerRef.globalThumb(tag: "plex", "/library/1"), "/library/1", "a Plex poster path stays as it is")
    check(ServerRef.thumb("/library/1") == ("plex", "/library/1"), "a bare poster path is Plex's")
    check(ServerRef.thumb(ServerRef.globalThumb(tag: "emby-a1", "/Items/1/Images/Primary?tag=a:b")) == ("emby-a1", "/Items/1/Images/Primary?tag=a:b"),
          "another server's poster path comes back whole")
    eq(["plex", "other-1", "emby-b", "emby-a"].sorted(by: ServerRef.tagPrecedes), ["emby-a", "emby-b", "plex", "other-1"],
       "servers by name, then by tag")
    eq(ServerKind.ofTag("plex"), .plex, "kind of the Plex tag")
    eq(ServerKind.ofTag("emby-a1"), .emby, "kind of an Emby tag")
    check(ServerKind.ofTag("jf-1") == nil, "a tag no kind claims")
    eq(ServerRef.label(of: "603"), "Plex", "a Plex title's play button")
    eq(ServerRef.label(of: "emby-a1:603"), "Emby", "an Emby title's play button")
    eq(ServerRef.label(of: "jf-1:603"), "Media Server", "a title of an unknown server")
    check(ServerAddress.holds(URL(string: "http://h:8096/emby/Items")!, base: "http://h:8096/emby"), "an address on the server")
    check(ServerAddress.holds(URL(string: "http://h:8096/emby/Items")!, base: "http://h:8096/emby/"), "a base that ends in a slash")
    check(!ServerAddress.holds(URL(string: "http://h:80961/Items")!, base: "http://h:8096"), "an address that only starts alike")
    check(!ServerAddress.holds(URL(string: "http://h/x")!, base: ""), "no base holds nothing")

    // MARK: Names

    ServerNaming.setUp([], requests: nil)
    eq(ServerNaming.name, "Plex", "with none set up the name is Plex")
    check(!ServerNaming.isSeveral && !ServerNaming.requestsNamed, "none is not several")
    ServerNaming.setUp([.emby], requests: nil)
    eq(ServerNaming.name, "Emby", "one server names itself")
    eq(ServerNaming.requests, "Emby", "requests go to the one server")
    ServerNaming.setUp([.plex, .emby], requests: nil)
    eq(ServerNaming.name, "Media Server", "several are the media server")
    check(ServerNaming.isSeveral, "several")
    eq(ServerNaming.requests, "Media Server", "requests with nothing said")
    ServerNaming.setUp([.plex, .emby], requests: .emby)
    eq(ServerNaming.requests, "Emby", "the request server said where it adds to")
    check(ServerNaming.requestsNamed, "and it is named")
    ServerNaming.setUp([.plex], requests: nil)
    eq(ServerNaming.name, "Plex", "Plex alone")

    // MARK: Tagged sessions

    let embyEpisode = anEpisode("e1", of: "20", 1, 1, seen: 5)
    let embyServer = FakeServer(.emby, id: "emby-a1", libraryKeys: ["m", "s"], movies: [aMovie("10", tmdb: "603")], shows: [aShow("20", tmdb: "1")],
                                episodes: ["20": [embyEpisode]], onDeck: [embyEpisode], favorites: [aMovie("10")])
    let emby = TaggedSession(embyServer)
    eq(emby.tag, "emby-a1", "an Emby session's tag is its server id")
    eq(await emby.libraryPage("m", start: 0, size: 10)?.items.first?.ratingKey, "emby-a1:10", "keys come out global")
    eq(await emby.libraryPage("m", start: 0, size: 10)?.items.first?.thumb, "ms-thumb:emby-a1:/thumb/10", "posters say whose they are")
    eq(await emby.item("emby-a1:10")?.ratingKey, "emby-a1:10", "one item")
    eq(await emby.episodes(showKey: "emby-a1:20")?.first?.showKey, "emby-a1:20", "an episode's show is global too")
    eq(await emby.onDeck()?.first?.showThumb, "ms-thumb:emby-a1:/show/20", "and its show's poster")
    eq(await emby.recentlyAdded(libraryKey: "m")?.count, 1, "recently added")
    eq(await emby.recentEpisodes(libraryKey: "s")?.first?.ratingKey, "emby-a1:e1", "recent episodes")
    eq(await emby.introMarker("emby-a1:e1")?.endMs, 2, "intro")
    eq(await emby.favorites()?.first?.ratingKey, "emby-a1:10", "favorites")
    embyServer.clearCalls()
    _ = await emby.timeline("emby-a1:10", state: "playing", positionMs: 7, durationMs: 9)
    _ = await emby.markWatched("emby-a1:10", watched: false)
    _ = await emby.setFavorite("emby-a1:10", on: true)
    eq(embyServer.calls, ["playing 10 7", "unwatched 10", "favorite 10 true"], "the server only sees its own keys")
    eq(emby.transcodeURL(ratingKey: "emby-a1:10", maxKbps: 1, sessionId: "s")?.absoluteString, "http://emby-a1.test:8096/t/10", "transcode of its own key")
    eq(emby.posterURL(thumb: "ms-thumb:emby-a1:/thumb/10", width: 1)?.absoluteString, "http://emby-a1.test:8096/thumb/10", "poster on its own server")
    eq(emby.playbackURL(partKey: "/v")?.absoluteString, "http://emby-a1.test:8096/v", "play address")
    eq(emby.fixFor(cannotPlayHere: true, httpStatus: 0, alreadyTranscoding: false), .useTranscode, "fixes pass through")
    check(emby.kind == .emby && emby.serverId == "emby-a1" && emby.route == .local && emby.serverHasPass, "what the session says of itself")
    eq(emby.playbackHeaders, ["X-Token": "token-emby-a1"], "its own headers")
    let plexMovie = aMovie("10", tmdb: "603")
    let plexServer = FakeServer(movies: [plexMovie], shows: [aShow("30", tmdb: "1")])
    let plex = TaggedSession(plexServer)
    eq(plex.tag, "plex", "the Plex tag, whatever its server id")
    eq(await plex.libraryPage("m", start: 0, size: 10)?.items, [plexMovie], "Plex items pass through untouched")
    embyServer.setSilent(true)
    check(await emby.libraryPage("m", start: 0, size: 1) == nil, "no answer is no page")
    embyServer.setSilent(false)
    let plain = PlainSession()
    check(await plain.favorites() == nil, "a server without favorites has none")
    check(await plain.setFavorite("1", on: true) == false, "and takes none")

    // MARK: One library from many

    let alone = await libraryOf([FakeServer(movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "5"), aMovie("3")], shows: [aShow("9")])])
    eq(alone.movies.map(\.ratingKey), ["1", "2", "3"], "one server's list is exactly what it sent, two editions and all")
    eq(alone.copies(of: "1", isMovie: true).map(\.ratingKey), ["1"], "one server, one copy")
    eq(alone.others(of: "1", isMovie: true), [], "and no others")
    eq(alone.lastWatched(movie: "1")?.ratingKey, "1", "nothing else to resume from")

    var both = await libraryOf([
        FakeServer(movies: [aMovie("1", tmdb: "5", seen: 10), aMovie("2", tmdb: "6"), aMovie("3"), aMovie("7", tmdb: "")], shows: [aShow("9", tmdb: "77", seen: 3)]),
        FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5", seen: 20), aMovie("51", tmdb: "8", minutes: 200), aMovie("52")],
                   shows: [aShow("60", tmdb: "77", seen: 4)]),
    ])
    eq(both.servers.map(\.tag), ["emby-a1", "plex"], "servers in the order they are offered")
    eq(both.movies.map(\.ratingKey), ["emby-a1:50", "emby-a1:51", "emby-a1:52", "2", "3", "7"], "a title on both is one entry")
    eq(both.shows.map(\.ratingKey), ["emby-a1:60"], "a show too")
    eq(both.copies(of: "1", isMovie: true).map(\.ratingKey), ["emby-a1:50", "1"], "both copies, alphabetical by server")
    eq(both.copies(of: "emby-a1:50", isMovie: true).map(\.ratingKey), ["emby-a1:50", "1"], "the same from either copy")
    eq(both.copies(of: "2", isMovie: true).map(\.ratingKey), ["2"], "only one has it")
    eq(both.copies(of: "3", isMovie: true).map(\.ratingKey), ["3"], "a title without a TMDB id is only itself")
    eq(both.copies(of: "404", isMovie: true), [], "a title not there")
    eq(both.others(of: "9", isMovie: false).map(\.ratingKey), ["emby-a1:60"], "the other server's show")
    check(both.find("jf:1", isMovie: true) == nil, "a server not there")
    eq(both.lastWatched(movie: "1")?.ratingKey, "emby-a1:50", "the copy watched last")
    check(both.lastWatched(movie: "404") == nil, "no such movie")
    eq(both.watchIndex(over: ["movie:999": 1]), ["movie:999": 1, "movie:5": 20_000, "movie:6": 0, "movie:8": 0, "tv:77": 4_000],
       "when any server last saw each title")

    let unchanged = both
    check(!both.take(both.servers[0]), "the same rows again are no change")
    eq(both, unchanged, "and leave everything alone")
    check(!both.take(ServerRows(tag: "plex", libraries: [], movies: [], shows: [], complete: false)), "a read that broke off is not taken")
    eq(both, unchanged, "over a whole one")
    check(both.take(ServerRows(tag: "plex", libraries: [], movies: [aMovie("2", tmdb: "6")], shows: [])), "new rows are")
    eq(both.servers.first { $0.tag == "emby-a1" }, unchanged.servers.first { $0.tag == "emby-a1" }, "the other server keeps its rows")
    check(!both.keepOnly(["plex", "emby-a1"]), "every server still set up")
    check(both.keepOnly(["plex"]), "one signed out")
    eq(both.movies.map(\.ratingKey), ["2"], "its titles go, the other's stay")

    let editions = await libraryOf([
        FakeServer(movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "5")]),
        FakeServer(.emby, id: "emby-a1", movies: [aMovie("9", tmdb: "4")]),
    ])
    eq(editions.movies.map(\.ratingKey), ["emby-a1:9", "1", "2"], "two editions on one server both stay")

    // MARK: Reading

    let many = FakeServer(movies: (0..<450).map { aMovie("\($0)") }, shows: [aShow("s")])
    let rows = await ServerLibraryReader.read(TaggedSession(many))
    eq(rows?.movies.count, 450, "every page is read")
    eq(many.calls, ["libraries", "page m 0", "page m 200", "page m 400", "page s 0"], "a refresh costs one list and a call per 200 titles")
    let some = FakeServer(libraryKeys: ["s"], movies: [aMovie("1")], shows: [aShow("s")])
    let someRows = await ServerLibraryReader.read(TaggedSession(some))
    eq(someRows?.movies.count, 0, "a library not chosen is not read")
    eq(some.calls, ["libraries", "page s 0"], "nor asked for")
    let off = FakeServer(movies: [aMovie("1")])
    off.setSilent(true)
    check(await ServerLibraryReader.read(TaggedSession(off)) == nil, "no answer, no rows")
    let breaks = FakeServer(movies: [aMovie("1")], shows: [aShow("s")], delay: { _ in })
    let broken = BrokenPages(inner: breaks)
    eq(await ServerLibraryReader.read(TaggedSession(broken))?.complete, false, "a read that broke off says so")
    eq(await ServerLibraryReader.recent(TaggedSession(some), libraries: await some.libraries() ?? []).map(\.ratingKey), ["s"], "recent of the chosen libraries")
    eq(await ServerLibraryReader.recent(TaggedSession(off), libraries: [ServerLibrary(key: "m", title: "M", type: .movie)]), [], "recent of a silent server")

    // Two servers cost what each alone would, and are asked at once: each waits for the other to be asked.
    let gate = Gate(2)
    let first = FakeServer(movies: [aMovie("1")], delay: { if $0 == "libraries" { await gate.arrive() } })
    let second = FakeServer(.emby, id: "emby-a1", movies: [aMovie("1")], delay: { if $0 == "libraries" { await gate.arrive() } })
    let sessions = ["plex": TaggedSession(first), "emby-a1": TaggedSession(second)]
    var taken: [String] = []
    await ServerLibraryReader.each(["emby-a1", "plex", "gone"], session: { sessions[$0] }) { await ServerLibraryReader.read($0) } take: { tag, _ in taken.append(tag) }
    eq(taken.sorted(), ["emby-a1", "plex"], "both answered, one that is not there did not")
    eq(first.calls, ["libraries", "page m 0", "page s 0"], "the first costs what it costs alone")
    eq(second.calls, first.calls, "and so does the second")

    // A slow server holds up none of the others.
    let release = Gate(2)
    let slow = FakeServer(.emby, id: "emby-a1", delay: { _ in await release.arrive() })
    let quick = FakeServer(onDeck: [aMovie("1")])
    let pair = ["plex": TaggedSession(quick), "emby-a1": TaggedSession(slow)]
    var order: [String] = []
    await ServerLibraryReader.each(["emby-a1", "plex"], session: { pair[$0] }) { await $0.onDeck() } take: { tag, _ in
        order.append(tag)
        if tag == "plex" { Task { await release.arrive() } }
    }
    eq(order, ["plex", "emby-a1"], "the quick answer is used before the slow one comes")

    // MARK: A read whose page goes away

    // A cancelled request gets no answer, as in the app. The page leaves while the first titles are asked for.
    for kept in [false, true] {
        let asking = Gate(2), left = Gate(2)
        let server = FakeServer(movies: [aMovie("1"), aMovie("2")], delay: { if $0 == "page m 0" { await asking.arrive(); await left.arrive() } })
        let session = CancellableSession(inner: server)
        let got = Answer()
        let page = Task { @MainActor in
            if kept { await ServerLibraryReader.toTheEnd { got.rows = await ServerLibraryReader.read(TaggedSession(session)) } }
            else { got.rows = await ServerLibraryReader.read(TaggedSession(session)) }
        }
        await asking.arrive()
        page.cancel()
        await left.arrive()
        await page.value
        guard let rows = got.rows else { check(false, "the read ended"); continue }
        var shown = MultiServerLibrary()
        eq(rows.saysNothing, !kept, kept ? "a read runs to its end after its page left" : "a read cancelled with its page says nothing")
        eq(shown.take(rows), kept, kept ? "and is shown" : "so it is not kept as an empty library")
        eq(shown.servers.count, kept ? 1 : 0, kept ? "with the server read" : "and the server still counts as not read")
        eq(shown.movies.map(\.ratingKey), kept ? ["1", "2"] : [], "with the titles it got")
    }
    var bare = MultiServerLibrary()
    check(bare.take(ServerRows(tag: "plex", libraries: [], movies: [], shows: [])) && bare.servers.count == 1, "a server that really has nothing is taken")
    check(!ServerRows(tag: "plex", libraries: [], movies: [aMovie("1")], shows: [], complete: false).saysNothing, "part of a library is better than none")

    // MARK: Arrivals

    let now: Int64 = 10_000_000
    let plexNew = FakeServer(movies: [aMovie("1", tmdb: "5", added: now - 50), aMovie("2", added: now - 40)], shows: [aShow("9", tmdb: "77")],
                             episodes: ["9": [anEpisode("91", of: "9", 2, 1, added: now - 5)]])
    let embyNew = FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5", added: now - 10)], shows: [aShow("60", tmdb: "77")],
                             episodes: ["60": [anEpisode("61", of: "60", 2, 2, added: now - 9)]])
    let newLibrary = await libraryOf([plexNew, embyNew])
    let addedMovies = ["plex": await ServerLibraryReader.arrivals(TaggedSession(plexNew), movies: true) ?? [],
                       "emby-a1": await ServerLibraryReader.arrivals(TaggedSession(embyNew), movies: true) ?? []]
    eq(newLibrary.arrivals(addedMovies, movies: true, nowSec: now, max: 20).map(\.item.ratingKey), ["emby-a1:50", "2"], "added on both, listed once")
    let addedShows = ["plex": await ServerLibraryReader.arrivals(TaggedSession(plexNew), movies: false) ?? [],
                      "emby-a1": await ServerLibraryReader.arrivals(TaggedSession(embyNew), movies: false) ?? []]
    let newShows = newLibrary.arrivals(addedShows, movies: false, nowSec: now, max: 20)
    eq(newShows.map(\.item.ratingKey), ["9"], "a show with new episodes on both, listed once")
    eq(newShows.first?.label, "New Season", "with its label")
    eq(newLibrary.arrivals(["plex": [aMovie("404", added: now)]], movies: true, nowSec: now, max: 20).count, 0, "an arrival not in the library yet waits")
    check(await ServerLibraryReader.arrivals(TaggedSession(off), movies: true) == nil, "a silent server has no arrivals")

    // The Recently Added row.
    let onPlex = [aMovie("1", tmdb: "5", added: 50), aMovie("2", added: 40), aMovie("3", tmdb: "", added: 40), aShow("9", tmdb: "5")]
    let onEmby = [aMovie("emby-a1:50", tmdb: "5", added: 60), aMovie("emby-a1:51", added: 45), aMovie("emby-a1:51", added: 45)]
    eq(MultiServerLibrary.recents(["plex": onPlex, "emby-a1": onEmby]).map(\.ratingKey), ["emby-a1:50", "emby-a1:51", "2", "3", "9"],
       "recently added on two servers: newest first, a title on both once, a movie and a show with one id both")
    eq(MultiServerLibrary.recents(["plex": Array(onPlex.reversed())]), Array(onPlex.reversed()), "Plex alone keeps its own list and order")
    eq(MultiServerLibrary.recents(["plex": onPlex, "emby-a1": []]), onPlex, "a server that added nothing changes nothing")
    eq(MultiServerLibrary.recents([:]).count, 0, "no server, no row")

    // MARK: Continue Watching

    let p = FakeServer(movies: [aMovie("1", tmdb: "5", offset: 9, seen: 10), aMovie("2", offset: 9, seen: 50), aMovie("3", offset: 9, views: 1, seen: 99)],
                       shows: [aShow("9", tmdb: "77")])
    let e = FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5", offset: 3, seen: 20)], shows: [aShow("60", tmdb: "77")])
    let watching = await libraryOf([p, e])
    let deck = ["plex": [anEpisode("91", of: "9", 1, 1, seen: 40), anEpisode("92", of: "9", 1, 2, offset: 5, seen: 45)],
                "emby-a1": [anEpisode("emby-a1:61", of: "emby-a1:60", 1, 3, seen: 60)]]
    eq(ServerContinue.entries(watching, onDeck: deck) { _ in true }.map(\.item.ratingKey), ["emby-a1:61", "2", "emby-a1:50"],
       "newest first, one card for a title on both servers: the copy watched last")
    eq(ServerContinue.entries(watching, onDeck: deck) { $0.item.ratingKey != "emby-a1:61" }.map(\.item.ratingKey), ["2", "92", "emby-a1:50"],
       "hiding one server's copy leaves the other's")
    let onlyPlex = await libraryOf([p])
    eq(ServerContinue.entries(onlyPlex, onDeck: ["plex": deck["plex"]!]) { _ in true }.map(\.item.ratingKey), ["2", "92", "1"], "Plex alone")
    eq(ServerContinue.entries(onlyPlex, onDeck: ["plex": [anEpisode("a", of: "x", 1, 1, seen: 4), anEpisode("b", of: "y", 1, 1, seen: 4)]]) { $0.isShow }.map(\.item.ratingKey),
       ["a", "b"], "the same time keeps one order")
    let entry = PlexContinueEntry(item: anEpisode("91", of: "9", 1, 4, offset: 20 * 60_000))
    check(entry.id == "s:9" && entry.title == "Show 9" && entry.subtitle == "S1 E4" && entry.thumb == "/show/9", "an episode's card")
    eq(entry.progress, 0.5, "half way")
    let film = PlexContinueEntry(item: aMovie("1", minutes: 0))
    check(film.id == "m:1" && film.title == "Movie 1" && film.subtitle == nil && film.thumb == "/thumb/1" && film.progress == 0, "a movie's card")
    let loose = PlexContinueEntry(item: ServerItem(ratingKey: "7", type: .episode, title: "Pilot", year: nil, thumb: "/t", summary: nil, partKey: nil, season: nil, episode: nil))
    check(loose.id == "s:7" && loose.title == "Pilot" && loose.subtitle == "Pilot" && loose.thumb == "/t", "an episode that names no show")

    // MARK: Playlist episodes

    let marks = EpisodeMarks.latest([[anEpisode("a", of: "s", 1, 1, seen: 5), anEpisode("b", of: "s", 1, 2, seen: 5), anEpisode("c", of: "s", 1, 3), anEpisode("d", of: "s", 1, 3)],
                                     [anEpisode("x", of: "t", 1, 1, seen: 9), anEpisode("y", of: "t", 1, 2, seen: 5)]])
    eq(marks.mapValues(\.ratingKey), ["1|1": "x", "1|2": "b"], "the copy watched last, and nothing from a number listed twice")

    // The same title on two servers is one sure copy for a playlist title without a TMDB id.
    let named = PlexCopyIndex(items: [aMovie("emby-a1:1", title: "Heat", year: 1995), aMovie("2", title: "Heat", year: 1995)], clean: LibraryTitle.clean)
    eq(named.copy(tmdbId: nil, cleanTitle: "heat", year: 1995)?.ratingKey, "emby-a1:1", "two servers with one title are no clash")
    let clash = PlexCopyIndex(items: [aMovie("1", title: "Heat", year: 1995), aMovie("2", title: "Heat", year: 1995), aMovie("3", title: "Heat", year: 1995)],
                              clean: LibraryTitle.clean)
    check(clash.copy(tmdbId: nil, cleanTitle: "heat", year: 1995) == nil, "two titles on one server are")
}

/// Holds everyone who arrives until `count` have.
actor Gate {
    private let count: Int
    private var here = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { self.count = count }
    func arrive() async {
        here += 1
        if here >= count {
            waiting.forEach { $0.resume() }
            waiting = []
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }
}

@MainActor private final class Answer { var rows: ServerRows? }

/// Gives no answer to a call whose task was cancelled, as the network does.
private struct CancellableSession: MediaServerSession {
    let inner: FakeServer
    var kind: ServerKind { inner.kind }
    var serverId: String { inner.serverId }
    var libraryKeys: [String]? { inner.libraryKeys }
    var route: ServerRoute { inner.route }
    var serverHasPass: Bool { inner.serverHasPass }
    var baseURL: String { inner.baseURL }
    var playbackHeaders: [String: String] { inner.playbackHeaders }
    private func ask<T: Sendable>(_ call: () async -> T?) async -> T? { let answer = await call(); return Task.isCancelled ? nil : answer }
    func libraries() async -> [ServerLibrary]? { await ask { await inner.libraries() } }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? { await ask { await inner.libraryPage(key, start: start, size: size) } }
    func item(_ ratingKey: String) async -> ServerItem? { nil }
    func episodes(showKey: String) async -> [ServerItem]? { nil }
    func onDeck() async -> [ServerItem]? { nil }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? { nil }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? { nil }
    func introMarker(_ ratingKey: String) async -> IntroMarker? { nil }
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool { false }
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool { false }
    func playbackURL(partKey: String) -> URL? { nil }
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? { nil }
    func posterURL(thumb: String, width: Int) -> URL? { nil }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? { nil }
}

/// Lists its libraries but never answers with a page.
private struct BrokenPages: MediaServerSession {
    let inner: FakeServer
    var kind: ServerKind { .plex }
    var serverId: String { inner.serverId }
    var libraryKeys: [String]? { nil }
    var route: ServerRoute { .local }
    var serverHasPass: Bool { true }
    var baseURL: String { inner.baseURL }
    var playbackHeaders: [String: String] { [:] }
    func libraries() async -> [ServerLibrary]? { await inner.libraries() }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? { nil }
    func item(_ ratingKey: String) async -> ServerItem? { nil }
    func episodes(showKey: String) async -> [ServerItem]? { nil }
    func onDeck() async -> [ServerItem]? { nil }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? { nil }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? { nil }
    func introMarker(_ ratingKey: String) async -> IntroMarker? { nil }
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool { false }
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool { false }
    func playbackURL(partKey: String) -> URL? { nil }
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? { nil }
    func posterURL(thumb: String, width: Int) -> URL? { nil }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? { nil }
}

/// A Plex session, which leaves favorites to the protocol.
private func PlainSession() -> any MediaServerSession { BrokenPages(inner: FakeServer()) }

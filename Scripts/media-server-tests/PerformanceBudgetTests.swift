// What Plex costs, and Plex, Emby and Jellyfin together, in exact requests. Emby and Jellyfin alone are
// in their own files. A number that changes here is a change someone waits for: see docs/Performance.md.

import Foundation

/// One server's library of `movies` movies and `shows` shows, a page at a time, the same titles on
/// every server.
private func library(_ kind: ServerKind, movies: Int, shows: Int) -> FakeTransport {
    FakeTransport { req in
        let path = pathOf(req.url)
        func rows(_ total: Int, _ start: String, _ size: String, _ row: (Int) -> String) -> String {
            let from = Int(queryOf(req.url, start) ?? "") ?? 0
            let to = min(total, from + (Int(queryOf(req.url, size) ?? "") ?? 0))
            return (from..<max(from, to)).map(row).joined(separator: ",")
        }
        if kind == .plex {
            if path == "/library/sections" { return res200(fixtureText("plex-sections.json")) }
            if path == "/library/onDeck" { return res200(#"{"MediaContainer":{"size":0}}"#) }
            guard path == "/library/sections/1/all" || path == "/library/sections/2/all" else { return res(404) }
            let isMovie = path == "/library/sections/1/all"
            let total = isMovie ? movies : shows
            let list = rows(total, "X-Plex-Container-Start", "X-Plex-Container-Size") { i in
                #"{"ratingKey":"\#(isMovie ? "m" : "s")\#(i)","type":"\#(isMovie ? "movie" : "show")","title":"Title \#(i)","Guid":[{"id":"tmdb://\#(i + 1)"}]}"#
            }
            return res200(#"{"MediaContainer":{"totalSize":\#(total),"Metadata":[\#(list)]}}"#)
        }
        let emby = kind == .emby
        if path.hasSuffix(emby ? "/Views" : "/UserViews") { return res200(fixtureText(emby ? "emby/views.json" : "jellyfin/views.json")) }
        guard path.hasSuffix("/Items") else { return res(404) }
        // Emby writes ParentId, Jellyfin parentId; the movie library is the first in both fixtures.
        let parent = queryOf(req.url, emby ? "ParentId" : "parentId") ?? ""
        let isMovie = parent == "lib-movies" || parent.hasSuffix("b001")
        let total = isMovie ? movies : shows
        let list = rows(total, emby ? "StartIndex" : "startIndex", emby ? "Limit" : "limit") { i in
            #"{"Id":"\#(isMovie ? "m" : "s")\#(i)","Name":"Title \#(i)","Type":"\#(isMovie ? "Movie" : "Series")","ProviderIds":{"Tmdb":"\#(i + 1)"}}"#
        }
        return res200(#"{"Items":[\#(list)],"TotalRecordCount":\#(total)}"#)
    }
}

private func session(_ kind: ServerKind, _ net: FakeTransport) -> TaggedSession {
    switch kind {
    case .plex:
        let link = PlexLink(connection: PlexConnection(uri: "http://192.168.1.10:32400", local: true, relay: false), serverHasPass: true)
        return TaggedSession(PlexMediaSession(client: PlexClient(transport: net, clientId: "c"), link: link, token: "t", serverId: "plex-1", libraryKeys: nil))
    case .emby:
        return TaggedSession(EmbyMediaSession(client: EmbyClient(transport: net, deviceId: "d", version: "1"), baseURL: "http://192.168.1.20:8096/emby",
                                              token: "t", userId: "u", serverId: ServerKind.emby.tag("e1"), libraryKeys: nil, route: .local, plays: ServerPlays()))
    default:
        return TaggedSession(JellyfinMediaSession(client: JellyfinClient(transport: net, deviceId: "d", version: "1"), baseURL: "http://192.168.1.30:8096",
                                                  token: "t", userId: "u", serverId: ServerKind.jellyfin.tag("j1"), libraryKeys: nil, route: .local, plays: ServerPlays()))
    }
}

private func counts(_ net: FakeTransport) -> [String: Int] {
    Dictionary(net.requests.map { (pathOf($0.url), 1) }, uniquingKeysWith: +)
}

@MainActor func performanceBudgetTests() async {
    // Plex alone: the list of libraries, then 200 titles a request.
    let net = library(.plex, movies: 5_000, shows: 1_000)
    let plex = session(.plex, net)
    var lib = MultiServerLibrary()
    lib.take(await ServerLibraryReader.read(plex)!)
    eq(counts(net), ["/library/sections": 1, "/library/sections/1/all": 25, "/library/sections/2/all": 5], "a Plex refresh asks once per page")
    check(lib.movies.count == 5_000 && lib.shows.count == 1_000, "and reads every title")
    let first = net.requests.count
    let again = await ServerLibraryReader.read(plex)!
    eq(net.requests.count - first, 31, "an unchanged one reads the pages again")
    check(!lib.take(again), "and changes nothing, so nothing is redrawn or written")
    let before = net.requests.count
    _ = await plex.onDeck()
    eq(net.requests.count - before, 1, "Continue Watching costs Plex's one list")

    // All three: each costs what it costs alone, and a title on all of them is listed once.
    let kinds: [ServerKind] = [.plex, .emby, .jellyfin]
    let nets = kinds.map { library($0, movies: 1_000, shows: 200) }
    let sessions = Dictionary(uniqueKeysWithValues: zip(kinds, nets).map { kind, net in
        let one = session(kind, net)
        return (one.tag, one)
    })
    var all = MultiServerLibrary()
    await ServerLibraryReader.each(Array(sessions.keys), session: { sessions[$0] }) { await ServerLibraryReader.read($0) } take: { _, rows in all.take(rows) }
    eq(nets.map(\.requests.count), [7, 7, 7], "three servers cost three times one")
    check(all.movies.count == 1_000 && all.shows.count == 200, "titles on all three are listed once: \(all.movies.count), \(all.shows.count)")
}

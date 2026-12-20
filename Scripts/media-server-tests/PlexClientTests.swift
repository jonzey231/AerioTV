// PlexClient driven through a fake network: every call's address, headers and answer handling.

import Foundation

private let pms = "https://192-168-1-5.abc.plex.direct:32400"
private let testEndpoints = PlexEndpoints(account: "https://plextv.test", resources: "https://clients.test", discover: "https://discover.test")

/// A fake Plex: plex.tv, the server and the discover catalog, answering with the fixtures.
private func fakePlex() -> FakeTransport {
    FakeTransport { req in
        let path = pathOf(req.url)
        if req.url.hasPrefix("https://plextv.test") {
            if path == "/api/v2/pins" && req.method == "POST" { return res200(fixtureText("plex-pin.json")) }
            if path == "/api/v2/pins/4242" { return res200(fixtureText("plex-pin-claimed.json")) }
            if path == "/api/v2/user" { return res200(fixtureText("plex-user.json")) }
        }
        if req.url.hasPrefix("https://clients.test") && path == "/api/v2/resources" { return res200(fixtureText("plex-resources.json")) }
        if req.url.hasPrefix("https://discover.test") {
            if path == "/library/sections/watchlist/all" { return res200(fixtureText("plex-watchlist.json")) }
            if path == "/library/search" { return res200(fixtureText("plex-search.json")) }
            if path.hasPrefix("/actions/") { return res200("") }
        }
        guard req.url.hasPrefix(pms) else { return nil }
        switch path {
        case "/": return res200(fixtureText("plex-server-root.json"))
        case "/library/sections": return res200(fixtureText("plex-sections.json"))
        case "/library/sections/1/all", "/library/sections/1/recentlyAdded": return res200(fixtureText("plex-movies-page.json"))
        case "/library/sections/2/all": return res200(fixtureText("plex-recent-episodes.json"))
        case "/library/onDeck": return res200(fixtureText("plex-ondeck.json"))
        case "/library/metadata/2010101": return res200(fixtureText("plex-episode-intro.json"))
        case "/library/metadata/201/allLeaves": return res200(fixtureText("plex-all-leaves.json"))
        case "/library/metadata/107": return res200(#"{"MediaContainer":{"Metadata":[{"ratingKey":"107","type":"movie","title":"The Long Weekend"}]}}"#)
        case "/library/metadata/999": return res200(#"{"MediaContainer":{"size":0}}"#)
        case "/:/timeline", "/:/scrobble", "/:/unscrobble": return res200("")
        default: return res(404, "<html>Not Found</html>")
        }
    }
}

func plexClientTests() async {
    let fake = fakePlex()
    let client = PlexClient(transport: fake, endpoints: testEndpoints, clientId: "client-1")
    let link = PlexLink(connection: PlexConnection(uri: pms, local: true, relay: false), serverHasPass: true)

    // Default endpoints are Plex's own.
    let defaults = PlexEndpoints()
    eq(defaults.account, "https://plex.tv", "plex.tv account endpoint")
    eq(defaults.resources, "https://clients.plex.tv", "resources endpoint")
    eq(defaults.discover, "https://discover.provider.plex.tv", "discover endpoint")

    // Sign-in.
    eq(await client.createPin(), PlexPin(id: 4242, code: "MOCK"), "create pin")
    eq(fake.last?.method, "POST", "create pin is a POST")
    eq(fake.last?.url, "https://plextv.test/api/v2/pins", "create pin address")
    check(fake.last?.headers["X-Plex-Token"] == nil, "no token before signing in")
    eq(await client.checkPin(PlexPin(id: 4242, code: "MOCK")), "mock-account-token", "check pin gives the token")
    eq(fake.last?.headers["code"], "MOCK", "check pin sends the code as a header")
    check(fake.last?.url.contains("MOCK") == false, "the code is not in the address")
    eq(await client.account(token: "acct"), PlexAccount(name: "Test Account", subscriptionActive: true), "account")
    eq(fake.last?.headers["X-Plex-Token"], "acct", "account sends the token header")

    // Servers.
    let found = await client.servers(token: "acct")
    eq(found?.map(\.id), ["mock-server", "friend"], "servers: players left out")
    eq(found?.first?.accessToken, "mock-server-token", "server token")
    eq(found?.last?.owned, false, "shared server")
    eq(found?.last?.connections.first?.local, false, "\"0\" reads as false")
    check(fake.last?.url.hasPrefix("https://clients.test/api/v2/resources?") == true, "resources endpoint")
    eq(queryOf(fake.last?.url ?? "", "includeHttps"), "1", "asks for https addresses")
    eq(queryOf(fake.last?.url ?? "", "includeRelay"), "1", "asks for relay addresses")

    // Library reads.
    eq(await client.libraries(link, token: "srv")?.map(\.title), ["Movies", "TV Shows"], "libraries")
    eq(fake.last?.url, pms + "/library/sections", "libraries address")
    eq(fake.last?.headers["X-Plex-Token"], "srv", "library reads carry the given token")
    let movies = await client.libraryPage(link, token: "srv", libraryKey: "1", start: 50, size: 25)
    eq(movies?.totalSize, 8, "library page total")
    eq(movies?.items.map(\.ratingKey), ["107", "102"], "library page items")
    eq(movies?.items.first?.tmdbId, "900107", "library page TMDB id")
    let pageURL = fake.last?.url ?? ""
    eq(pathOf(pageURL), "/library/sections/1/all", "library page path")
    eq(queryOf(pageURL, "sort"), "titleSort", "library page sort")
    eq(queryOf(pageURL, "includeGuids"), "1", "library page asks for ids")
    eq(queryOf(pageURL, "X-Plex-Container-Start"), "50", "library page start")
    eq(queryOf(pageURL, "X-Plex-Container-Size"), "25", "library page size")
    _ = await client.libraryPage(link, token: "srv", libraryKey: "a b/c&d", start: 0, size: 1)
    check(fake.last?.url.contains("/library/sections/a%20b%2Fc%26d/all?") == true, "a library key is encoded")

    let deck = await client.continueWatching(link, token: "srv")
    eq(deck?.map(\.ratingKey), ["105", "2010201"], "on deck")
    eq(deck?.last?.showTitle, "Prairie Doctors", "on deck episode's show")
    eq(pathOf(fake.last?.url ?? ""), "/library/onDeck", "on deck path")
    eq(queryOf(fake.last?.url ?? "", "X-Plex-Container-Size"), "50", "on deck size")

    eq(await client.recentlyAdded(link, token: "srv", libraryKey: "1")?.count, 2, "recently added")
    eq(pathOf(fake.last?.url ?? ""), "/library/sections/1/recentlyAdded", "recently added path")
    eq(queryOf(fake.last?.url ?? "", "X-Plex-Container-Size"), "30", "recently added size")

    let recentEps = await client.recentEpisodes(link, token: "srv", libraryKey: "2")
    eq(recentEps?.map(\.showKey), ["204", "202", "204"], "recent episodes keep their shows")
    eq(queryOf(fake.last?.url ?? "", "type"), "4", "recent episodes ask for episodes")
    eq(queryOf(fake.last?.url ?? "", "sort"), "addedAt:desc", "recent episodes newest first")
    eq(queryOf(fake.last?.url ?? "", "X-Plex-Container-Size"), "200", "recent episodes size")

    eq(await client.introMarker(link, token: "srv", ratingKey: "2010101"), IntroMarker(startMs: 5000, endMs: 65000),
       "intro marker: credits and a backwards marker are skipped")
    eq(queryOf(fake.last?.url ?? "", "includeMarkers"), "1", "intro asks for markers")
    check(await client.introMarker(link, token: "srv", ratingKey: "999") == nil, "no intro marker")
    check(await client.introMarker(link, token: "srv", ratingKey: "nope") == nil, "intro: a 404 is none")

    eq(await client.item(link, token: "srv", ratingKey: "107")?.title, "The Long Weekend", "one item")
    check(await client.item(link, token: "srv", ratingKey: "999") == nil, "an empty answer is no item")
    check(await client.item(link, token: "srv", ratingKey: "missing") == nil, "a 404 is no item")

    let eps = await client.episodes(link, token: "srv", showKey: "201")
    eq(eps?.map(\.ratingKey), ["2010101", "2010102", "2010201", "2010202"], "episodes in order, show row dropped")
    eq(pathOf(fake.last?.url ?? ""), "/library/metadata/201/allLeaves", "episodes path")
    check(await client.episodes(link, token: "srv", showKey: "404") == nil, "episodes: a 404 is nil, not empty")

    // Watch state.
    check(await client.timeline(link, token: "srv", ratingKey: "101", state: "paused", positionMs: 5000, durationMs: 60000), "timeline sent")
    eq(fake.last?.url, pms + "/:/timeline?ratingKey=101&key=%2Flibrary%2Fmetadata%2F101&identifier=com.plexapp.plugins.library&state=paused&time=5000&duration=60000",
       "timeline address")
    check(await client.markWatched(link, token: "srv", ratingKey: "101", watched: true), "scrobble")
    eq(fake.last?.url, pms + "/:/scrobble?identifier=com.plexapp.plugins.library&key=101", "scrobble address")
    check(await client.markWatched(link, token: "srv", ratingKey: "101", watched: false), "unscrobble")
    eq(pathOf(fake.last?.url ?? ""), "/:/unscrobble", "unscrobble address")
    let refused = PlexClient(transport: FakeTransport { _ in res(401, "{}") }, endpoints: testEndpoints, clientId: "c")
    check(!(await refused.timeline(link, token: "srv", ratingKey: "1", state: "playing", positionMs: 0, durationMs: 1)), "timeline refused")
    check(!(await refused.markWatched(link, token: "srv", ratingKey: "1", watched: true)), "scrobble refused")
    check(!(await refused.setWatchlisted(token: "t", discoverKey: "d", on: true)), "watchlist change refused")

    // Addresses the player and posters use.
    let poster = client.posterURL(link, thumb: "/library/metadata/101/thumb/1", width: 300)?.absoluteString ?? ""
    eq(poster, pms + "/photo/:/transcode?width=300&height=450&minSize=1&url=%2Flibrary%2Fmetadata%2F101%2Fthumb%2F1", "poster address")
    let tc = client.transcodeURL(link, ratingKey: "101", session: "s 1")?.absoluteString ?? ""
    eq(queryOf(tc, "maxVideoBitrate"), "20000", "transcode default bitrate")
    eq(queryOf(tc, "path"), "/library/metadata/101", "transcode path")
    eq(queryOf(tc, "session"), "s 1", "transcode session, encoded")
    eq(queryOf(tc, "X-Plex-Client-Identifier"), "client-1", "transcode client id")
    eq(queryOf(tc, "X-Plex-Platform"), PlexClient.platform, "transcode platform")
    eq(queryOf(tc, "protocol"), "hls", "transcode to HLS")
    eq(queryOf(client.transcodeURL(link, ratingKey: "1", session: "x", maxKbps: 1500)?.absoluteString ?? "", "maxVideoBitrate"), "1500", "transcode bitrate")
    let headers = client.playbackHeaders(token: "TOK")
    eq(headers, ["X-Plex-Token": "TOK", "X-Plex-Client-Identifier": "client-1", "X-Plex-Product": "AerioTV"], "playback headers")

    // The account's watchlist on Plex's catalog.
    let watchlist = await client.watchlist(token: "acct")
    eq(watchlist?.map(\.discoverKey), ["d900110", "d900112", "d900206", "d900103"], "watchlist, a key from the guid")
    eq(watchlist?[1].year, 2025, "a year sent as text")
    eq(watchlist?[1].tmdbId, "900112", "TMDB id after another id")
    check(fake.last?.url.hasPrefix("https://discover.test/library/sections/watchlist/all?") == true, "watchlist endpoint")
    eq(queryOf(fake.last?.url ?? "", "X-Plex-Container-Size"), "500", "watchlist size")
    let hits = await client.catalogSearch(token: "acct", query: "Heat & Dust")
    eq(hits?.map(\.discoverKey), ["d900107"], "catalog search reads hits wrapped one per result")
    check(fake.last?.url.contains("query=Heat%20%26%20Dust&") == true, "catalog search query encoded")
    eq(queryOf(fake.last?.url ?? "", "searchTypes"), "movies,tv", "catalog search kinds")
    check(await client.setWatchlisted(token: "acct", discoverKey: "d900110", on: true), "add to watchlist")
    eq(fake.last?.method, "PUT", "watchlist change is a PUT")
    eq(fake.last?.url, "https://discover.test/actions/addToWatchlist?ratingKey=d900110", "add address")
    check(await client.setWatchlisted(token: "acct", discoverKey: "d900110", on: false), "remove from watchlist")
    eq(fake.last?.url, "https://discover.test/actions/removeFromWatchlist?ratingKey=d900110", "remove address")

    // Every request: JSON, this install's id, and the token only in a header.
    for r in fake.requests {
        eq(r.headers["Accept"], "application/json", "accept json: \(pathOf(r.url))")
        eq(r.headers["X-Plex-Client-Identifier"], "client-1", "client id: \(pathOf(r.url))")
        eq(r.headers["X-Plex-Product"], "AerioTV", "product: \(pathOf(r.url))")
        eq(r.headers["X-Plex-Platform"], PlexClient.platform, "platform: \(pathOf(r.url))")
        check(!r.url.contains("acct") && !r.url.contains("srv") && !r.url.contains("X-Plex-Token"), "no token in the address: \(r.url)")
        eq(r.timeout, 15, "request timeout: \(pathOf(r.url))")
        check(r.body == nil, "Plex reads send no body")
    }

    // Answers that are not a success are nothing, not empty.
    for code in [199, 300, 301, 401, 404, 500, 503] {
        let c = PlexClient(transport: FakeTransport { _ in res(code, fixtureText("plex-sections.json")) }, endpoints: testEndpoints, clientId: "c")
        check(await c.libraries(link, token: "t") == nil, "status \(code) is not an answer")
    }
    for code in [200, 201, 204, 299] {
        let c = PlexClient(transport: FakeTransport { _ in res(code, fixtureText("plex-sections.json")) }, endpoints: testEndpoints, clientId: "c")
        eq(await c.libraries(link, token: "t")?.count, 2, "status \(code) is an answer")
    }
    let silent = PlexClient(transport: FakeTransport { _ in nil }, endpoints: testEndpoints, clientId: "c")
    check(await silent.createPin() == nil, "pin: unreachable")
    check(await silent.checkPin(PlexPin(id: 1, code: "A")) == nil, "check pin: unreachable")
    check(await silent.account(token: "t") == nil, "account: unreachable")
    check(await silent.servers(token: "t") == nil, "servers: unreachable is nil, not \"no servers\"")
    check(await silent.watchlist(token: "t") == nil, "watchlist: unreachable")
    check(await silent.catalogSearch(token: "t", query: "x") == nil, "search: unreachable")
    check(await silent.continueWatching(link, token: "t") == nil, "on deck: unreachable")
    check(await silent.recentlyAdded(link, token: "t", libraryKey: "1") == nil, "recently added: unreachable")
    check(await silent.recentEpisodes(link, token: "t", libraryKey: "1") == nil, "recent episodes: unreachable")
    let none = PlexClient(transport: FakeTransport { _ in res200("[]") }, endpoints: testEndpoints, clientId: "c")
    eq(await none.servers(token: "t")?.count, 0, "servers: an empty list is no servers")
    check(await none.libraryPage(link, token: "t", libraryKey: "1", start: 0, size: 1) == nil, "a page without a container is nil")
    let waiting = PlexClient(transport: FakeTransport { _ in res200(fixtureText("plex-pin.json")) }, endpoints: testEndpoints, clientId: "c")
    check(await waiting.checkPin(PlexPin(id: 4242, code: "MOCK")) == nil, "check pin while waiting")

    await plexConnectTests()
}

/// `connect` tries every address at once; the best one that answers wins.
private func plexConnectTests() async {
    let home = PlexConnection(uri: "https://home.test:32400", local: true, relay: false)
    let away = PlexConnection(uri: "https://away.test:32400", local: false, relay: false)
    let awayHTTP = PlexConnection(uri: "http://away-plain.test:32400", local: false, relay: false)
    let relayed = PlexConnection(uri: "https://relay.test:8443", local: false, relay: true)
    func server(_ c: [PlexConnection]) -> PlexServer {
        PlexServer(id: "s", name: "S", owned: true, accessToken: "server-token", connections: c)
    }
    let root = fixtureText("plex-server-root.json")
    let noPass = #"{"MediaContainer":{"myPlexSubscription":false}}"#

    // Home is down: the direct address wins over the relay, whatever answers first.
    let downHome = FakeTransport { req in
        if req.url.hasPrefix(home.uri) { return nil }
        if req.url.hasPrefix(away.uri) { try? await Task.sleep(nanoseconds: 50_000_000); return res200(root) }
        return res200(noPass)
    }
    let a = await PlexClient(transport: downHome, clientId: "c").connect(server([relayed, away, home]))
    eq(a?.connection, away, "direct beats relay even when the relay answers first")
    eq(a?.serverHasPass, true, "the server's pass is read from its root")
    for r in downHome.requests {
        eq(r.headers["X-Plex-Token"], "server-token", "probes use the server's own token")
        eq(r.timeout, 4, "probes use a short timeout")
        check(r.url.hasSuffix(":32400/") || r.url.hasSuffix(":8443/"), "probe asks for the server root: \(r.url)")
    }
    eq(Set(downHome.requests.map(\.url)).count, 3, "every address is tried")

    // A slow home address still wins over a fast remote one.
    let slowHome = FakeTransport { req in
        if req.url.hasPrefix(home.uri) { try? await Task.sleep(nanoseconds: 150_000_000); return res200(noPass) }
        return res200(root)
    }
    let b = await PlexClient(transport: slowHome, clientId: "c").connect(server([away, relayed, home]))
    eq(b?.connection, home, "the best ranked address waits for an answer")
    eq(b?.serverHasPass, false, "no pass on this server")

    // https before http within a kind, and an address that refuses is passed over.
    let refusesHTTPS = FakeTransport { req in req.url.hasPrefix(away.uri) ? res(401, "{}") : res200(root) }
    eq(await PlexClient(transport: refusesHTTPS, clientId: "c").connect(server([awayHTTP, away]))?.connection, awayHTTP,
       "a refusal is not an answer")
    let both = FakeTransport { _ in res200(root) }
    eq(await PlexClient(transport: both, clientId: "c").connect(server([awayHTTP, away]))?.connection, away, "https first")

    // The best answers at once: the slower probes are cancelled rather than waited out.
    let cancelled = Counter()
    let quick = FakeTransport { req in
        if req.url.hasPrefix(home.uri) { return res200(root) }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        if Task.isCancelled { cancelled.bump() }
        return res200(root)
    }
    let started = Date()
    let c = await PlexClient(transport: quick, clientId: "c").connect(server([away, relayed, home]))
    eq(c?.connection, home, "home answers")
    check(Date().timeIntervalSince(started) < 3, "slower probes do not hold the answer (\(Date().timeIntervalSince(started)) s)")
    eq(cancelled.value, 2, "the other probes are cancelled")

    // Nothing answers, or there is nowhere to try.
    check(await PlexClient(transport: FakeTransport { _ in nil }, clientId: "c").connect(server([home, away])) == nil, "no address answers")
    check(await PlexClient(transport: FakeTransport { _ in res(500) }, clientId: "c").connect(server([home])) == nil, "an error is not an answer")
    check(await PlexClient(transport: both, clientId: "c").connect(server([])) == nil, "no addresses")
}

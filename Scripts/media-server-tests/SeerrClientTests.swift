// SeerrClient driven through a fake network: addresses, the session cookie, and how each answer reads.

import Foundation

private let seerrBase = "https://seerr.test"
private let session = "connect.sid=s%3Aabc.def"

private func fakeSeerr(meStatus: Int = 200, requestStatus: Int = 200) -> FakeTransport {
    FakeTransport { req in
        let path = pathOf(req.url)
        switch path {
        case "/api/v1/status": return res200(#"{"version":"2.0.0-mock"}"#)
        case "/api/v1/auth/me": return res(meStatus, #"{"id":1,"displayName":"Test Account","permissions":2}"#)
        case "/api/v1/request":
            if req.method == "GET" { return res(requestStatus, fixtureText("seerr-requests.json")) }
            return res(201, #"{"id":100}"#)
        case "/api/v1/search/keyword", "/api/v1/search/company":
            return res200(#"{"page":1,"totalPages":1,"results":[{"id":5,"name":"christmas eve"},{"id":207317,"name":"Christmas"},{"id":"9","name":"xmas"}]}"#)
        case "/api/v1/tv/900204": return res200(fixtureText("seerr-tv-detail.json"))
        case "/api/v1/movie/900101": return res200(#"{"id":900101,"title":"The Harbour Light","releaseDate":"2021-03-15","mediaInfo":{"status":5}}"#)
        default:
            if path.hasPrefix("/api/v1/discover/") || path == "/api/v1/search" || path.hasSuffix("/recommendations") {
                return res200(fixtureText("seerr-trending.json"))
            }
            return res(404, #"{"message":"Not Found"}"#)
        }
    }
}

func seerrClientTests() async {
    let fake = fakeSeerr()
    let client = SeerrClient(transport: fake, baseURL: seerrBase)

    // Discover lists.
    let expectedPaths: [SeerrList: String] = [.trending: "trending", .popularMovies: "movies", .popularShows: "tv",
                                              .upcomingMovies: "movies/upcoming", .upcomingShows: "tv/upcoming"]
    eq(SeerrList.allCases.count, 5, "five discover lists")
    for list in SeerrList.allCases {
        let page = await client.list(list, session: session, page: 2)
        eq(fake.last?.url, "\(seerrBase)/api/v1/discover/\(expectedPaths[list] ?? "?")?page=2", "list address: \(list)")
        eq(page?.items.map(\.tmdbId), [900101, 900201, 900111, 900109], "list rows: \(list)")
    }
    _ = await client.list(.trending, session: session)
    eq(queryOf(fake.last?.url ?? "", "page"), "1", "the first page by default")
    let trending = await client.list(.trending, session: session)
    eq(trending?.totalPages, 4, "total pages")
    eq(trending?.items[1].rating, nil, "a zero vote is no rating")
    eq(trending?.items[2].rating, 6.1, "a vote sent as text")
    eq(trending?.items[2].download?.percent, 62, "download percent")
    eq(trending?.items[2].download?.finishesAt, ISO8601DateFormatter().date(from: "2026-12-19T12:00:00Z"), "finish time without fractions")
    eq(trending?.items[3].year, nil, "an empty date is no year")

    // Search, encoded the way the server accepts.
    _ = await client.search("a+b c/d", session: session, page: 3)
    eq(fake.last?.url, "\(seerrBase)/api/v1/search?query=a%2Bb%20c%2Fd&page=3", "search address")
    _ = await client.search("Amélie", session: session)
    check(URL(string: fake.last?.url ?? "") != nil, "a search for letters outside ASCII is still an address")

    // Title pages.
    _ = await client.recommendations(tmdbId: 900101, isMovie: true, session: session)
    eq(pathOf(fake.last?.url ?? ""), "/api/v1/movie/900101/recommendations", "movie recommendations")
    _ = await client.recommendations(tmdbId: 900204, isMovie: false, session: session)
    eq(pathOf(fake.last?.url ?? ""), "/api/v1/tv/900204/recommendations", "show recommendations")
    let movie = await client.detail(tmdbId: 900101, isMovie: true, session: session)
    eq(movie?.title.title, "The Harbour Light", "movie page")
    eq(movie?.title.status, .available, "movie page status")
    eq(movie?.seasons.count, 0, "a movie has no seasons")
    let show = await client.detail(tmdbId: 900204, isMovie: false, session: session)
    eq(show?.seasons.map(\.number), [1, 2, 3], "show seasons in order, specials left out")
    eq(show?.seasons.map(\.available), [true, false, false], "season 1 is there")
    eq(show?.seasons.map(\.requested), [false, false, true], "a deleted season is not requested; a pending one is")
    eq(show?.nextEpisode, SeerrNextEpisode(season: 3, episode: 3, airDate: DayStamp(year: 2026, month: 12, day: 23)), "next episode")
    check(await client.detail(tmdbId: 1, isMovie: true, session: session) == nil, "a 404 page is nil")

    // Keywords and studios: the exact name, any case.
    eq(await client.keywordId("CHRISTMAS", session: session), 207317, "keyword by exact name")
    check(fake.last?.url.hasSuffix("/api/v1/search/keyword?query=CHRISTMAS") == true, "keyword search address")
    eq(await client.keywordId("christmas eve", session: session), 5, "keyword with a space")
    check(fake.last?.url.contains("query=christmas%20eve") == true, "keyword query encoded")
    eq(await client.keywordId("xmas", session: session), nil, "an id sent as text is not read")
    eq(await client.keywordId("easter", session: session), nil, "no such keyword")
    eq(await client.companyId("Christmas", session: session), 207317, "company by exact name")
    check(fake.last?.url.hasSuffix("/api/v1/search/company?query=Christmas") == true, "company search address")
    let blank = SeerrClient(transport: FakeTransport { _ in res(500, "oops") }, baseURL: seerrBase)
    eq(await blank.keywordId("christmas", session: session), nil, "keyword: a server error")
    eq(await blank.companyId("disney", session: session), nil, "company: a server error")

    _ = await client.movies(keywordId: 207317, session: session)
    eq(fake.last?.url, "\(seerrBase)/api/v1/discover/movies?keywords=207317", "movies by keyword")
    _ = await client.byBrand(Brand(id: 2, label: "Disney", isStudio: true), session: session)
    eq(fake.last?.url, "\(seerrBase)/api/v1/discover/movies/studio/2?page=1", "by studio")
    _ = await client.byBrand(Brand(id: 213, label: "Netflix", isStudio: false), session: session, page: 3)
    eq(fake.last?.url, "\(seerrBase)/api/v1/discover/tv/network/213?page=3", "by network")

    // My Requests: who am I, then only my requests.
    let mine = await client.myRequests(session: session)
    eq(mine?.map(\.tmdbId), [900110, 900111, 900205, 900202], "my requests, a request with no status skipped")
    eq(mine?.map(\.isMovie), [true, true, false, false], "a request's kind from its media when it has none")
    eq(mine?[1].download?.leftBytes, 1_000_000_000, "a request's download")
    eq(mine?[3].seasonsDone, true, "every season of the request is there")
    let reqURL = fake.last?.url ?? ""
    eq(pathOf(reqURL), "/api/v1/request", "requests address")
    eq(queryOf(reqURL, "requestedBy"), "1", "only this user's requests")
    eq(queryOf(reqURL, "take"), "100", "requests page size: an older request still waited for is not lost")
    eq(queryOf(reqURL, "sort"), "added", "newest first")
    let meFails = fakeSeerr(meStatus: 401)
    check(await SeerrClient(transport: meFails, baseURL: seerrBase).myRequests(session: session) == nil, "requests: signed out")
    eq(meFails.requests.count, 1, "requests are not read without knowing who is asking")
    let noId = FakeTransport { _ in res200(#"{"displayName":"x"}"#) }
    check(await SeerrClient(transport: noId, baseURL: seerrBase).myRequests(session: session) == nil, "requests: no user id")
    check(await SeerrClient(transport: fakeSeerr(requestStatus: 500), baseURL: seerrBase).myRequests(session: session) == nil, "requests: server error")

    // Every call with a session sends it as the cookie, and nothing else.
    for r in fake.requests {
        eq(r.headers["Cookie"], session, "session cookie: \(pathOf(r.url))")
        eq(r.headers["Accept"], "application/json", "accept json: \(pathOf(r.url))")
        check(r.url.hasPrefix(seerrBase + "/api/v1/"), "the versioned API: \(r.url)")
        check(!r.url.contains("connect.sid"), "the session is never in the address")
        eq(r.timeout, 15, "request timeout: \(pathOf(r.url))")
    }

    // Reachable and signed out.
    let probe = fakeSeerr()
    check(await SeerrClient(transport: probe, baseURL: seerrBase).reachable(), "reachable")
    eq(probe.last?.url, "\(seerrBase)/api/v1/status", "reachable asks for the status")
    eq(probe.last?.timeout, 2.5, "reachable is quick")
    check(probe.last?.headers["Cookie"] == nil, "reachable sends no session")
    check(!(await SeerrClient(transport: FakeTransport { _ in res(502, "<html>") }, baseURL: seerrBase).reachable()), "a bad gateway is not reachable")
    check(!(await SeerrClient(transport: FakeTransport { _ in nil }, baseURL: seerrBase).reachable()), "silence is not reachable")
    for (code, out) in [(401, true), (403, true), (200, false), (500, false), (404, false)] {
        let c = SeerrClient(transport: FakeTransport { _ in res(code) }, baseURL: seerrBase)
        eq(await c.signedOut(session: session), out, "signed out on \(code)")
    }
    check(!(await SeerrClient(transport: FakeTransport { _ in nil }, baseURL: seerrBase).signedOut(session: session)), "unreachable is not signed out")

    // Requests: the body, and what each answer means.
    let asks = FakeTransport { _ in res(201, "{}") }
    let asker = SeerrClient(transport: asks, baseURL: seerrBase)
    eq(await asker.request(tmdbId: 900110, isMovie: true, seasons: [1], session: session), .sent, "movie request sent")
    let movieBody = bodyObject(asks.last)
    eq(movieBody?["mediaType"] as? String, "movie", "movie request kind")
    eq(movieBody?["mediaId"] as? Int, 900110, "movie request id")
    check(movieBody?["seasons"] == nil, "a movie request names no seasons")
    eq(asks.last?.method, "POST", "a request is a POST")
    eq(pathOf(asks.last?.url ?? ""), "/api/v1/request", "request address")
    _ = await asker.request(tmdbId: 900206, isMovie: false, seasons: [1, 3], session: session)
    eq(bodyObject(asks.last)?["mediaType"] as? String, "tv", "show request kind")
    eq(bodyObject(asks.last)?["seasons"] as? [Int], [1, 3], "the seasons asked for")
    _ = await asker.request(tmdbId: 900206, isMovie: false, seasons: nil, session: session)
    eq(bodyObject(asks.last)?["seasons"] as? String, "all", "every season")
    let outcomes: [(Int, SeerrRequestResult)] = [(200, .sent), (201, .sent), (202, .alreadyRequested), (409, .alreadyRequested),
                                                 (401, .signedOut), (403, .signedOut), (400, .failed), (404, .failed), (500, .failed)]
    for (code, want) in outcomes {
        let c = SeerrClient(transport: FakeTransport { _ in res(code, "{}") }, baseURL: seerrBase)
        eq(await c.request(tmdbId: 1, isMovie: true, seasons: nil, session: session), want, "request answer \(code)")
    }
    // A 403 from a session that still works is a refusal; one whose session has ended is a sign-out.
    let refuses = FakeTransport { r in r.method == "POST" ? res(403, "{}") : res200(#"{"id":1}"#) }
    eq(await SeerrClient(transport: refuses, baseURL: seerrBase).request(tmdbId: 1, isMovie: true, seasons: nil, session: session),
       .notAllowed, "request: 403 while still signed in is not allowed")
    eq(await SeerrClient(transport: FakeTransport { _ in nil }, baseURL: seerrBase).request(tmdbId: 1, isMovie: true, seasons: nil, session: session),
       .failed, "request: unreachable")

    // Sign-in.
    let signIns: [(MediaHTTPResponse?, SeerrSignIn, String)] = [
        (MediaHTTPResponse(status: 200, body: "{}", setCookie: "connect.sid=s%3Axyz; Path=/; Expires=Fri, 01 Jan 2027 00:00:00 GMT; HttpOnly"),
         .ok(session: "connect.sid=s%3Axyz"), "a session"),
        (MediaHTTPResponse(status: 200, body: "{}", setCookie: nil), .refused, "a success with no session"),
        (MediaHTTPResponse(status: 401, body: #"{"message":"Unauthorized"}"#, setCookie: "connect.sid=abc"), .refused, "a refusal with a cookie"),
        (MediaHTTPResponse(status: 403, body: "  <!DOCTYPE html><title>Just a moment...</title>"), .blocked, "a protection page"),
        (MediaHTTPResponse(status: 403, body: "error code: 1010"), .blocked, "a Cloudflare browser check"),
        (MediaHTTPResponse(status: 500, body: "{}"), .refused, "a server error"),
        (nil, .unreachable, "no answer"),
    ]
    for (answer, want, what) in signIns {
        let fakeSignIn = FakeTransport { _ in answer }
        eq(await SeerrClient(transport: fakeSignIn, baseURL: seerrBase).signIn(plexToken: "plex-token"), want, "sign in: \(what)")
        eq(fakeSignIn.last?.url, "\(seerrBase)/api/v1/auth/plex", "sign in address")
        eq(bodyObject(fakeSignIn.last)?["authToken"] as? String, "plex-token", "sign in sends the Plex token in the body")
        check(fakeSignIn.last?.headers["Cookie"] == nil, "sign in sends no session")
    }

    // The session cookie, without its attributes.
    eq(SeerrClient.sessionCookie(nil), nil, "cookie: none")
    eq(SeerrClient.sessionCookie("theme=dark; Path=/"), nil, "cookie: another cookie")
    eq(SeerrClient.sessionCookie("connect.sid=abc"), "connect.sid=abc", "cookie: bare")
    eq(SeerrClient.sessionCookie("theme=dark; connect.sid=xyz; Path=/"), "connect.sid=xyz", "cookie: after another")
    eq(SeerrClient.sessionCookie("connect.sid=one, theme=dark"), "connect.sid=one", "cookie: folded headers")
}

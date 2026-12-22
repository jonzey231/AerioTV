// Jellyfin's answers, calls and play sessions, against the fixtures shared with Android
// (fixtures/jellyfin, whose README says which servers they were recorded from), and what a refresh
// costs in requests. What it shares with Emby is held by EmbyTests too.

import Foundation

private let address = "http://192.168.1.20:8096"
private let serverKey = "7c1d9e5b3a8f4c2e9b6d0f1a2c3e4b5d"
/// Jellyfin ids are 32 hex digits; the fixtures' end in a short number.
private func id(_ short: String) -> String { String(repeating: "0", count: 32 - short.count) + short }
private let userId = id("a001")
private func jellyfin(_ name: String) -> String { fixtureText("jellyfin/\(name).json") }

private func field(_ name: String, _ r: MediaHTTPRequest?) -> String? {
    guard let header = r?.headers["Authorization"], let from = header.range(of: "\(name)=\"") else { return nil }
    return String(header[from.upperBound...].prefix { $0 != "\"" })
}

/// Answers every Jellyfin call the app makes from the fixtures.
func jellyfinServer(_ override: @escaping @Sendable (MediaHTTPRequest) -> MediaHTTPResponse? = { _ in nil }) -> FakeTransport {
    FakeTransport { req in
        if let answer = override(req) { return answer }
        let movie = id("105")
        switch (req.method, pathOf(req.url)) {
        case ("GET", "/System/Info/Public"): return res200(jellyfin("system-info-public"))
        case ("GET", "/Users/Public"): return res200(jellyfin("users-public"))
        case ("POST", "/Users/AuthenticateByName"): return bodyObject(req)?["Pw"] as? String == "right" ? res200(jellyfin("authenticate")) : res(401)
        case ("GET", "/QuickConnect/Enabled"): return res200("true")
        case ("POST", "/QuickConnect/Initiate"): return res200(jellyfin("quickconnect-initiate"))
        case ("GET", "/QuickConnect/Connect"): return res200(jellyfin("quickconnect-approved"))
        case ("POST", "/Users/AuthenticateWithQuickConnect"): return res200(jellyfin("authenticate"))
        case ("GET", "/UserViews"): return res200(jellyfin("views"))
        case ("GET", "/Items"):
            if queryOf(req.url, "filters") == "IsFavorite" { return res200(jellyfin("favorites")) }
            if queryOf(req.url, "parentId") == id("b002") { return res200(jellyfin("series-page")) }
            return res200(jellyfin(queryOf(req.url, "startIndex") == "0" ? "movies-page-1" : "movies-page-2"))
        case ("GET", "/Items/Latest"):
            return res200(jellyfin(queryOf(req.url, "includeItemTypes") == "Episode" ? "latest-episodes" : "latest-movies"))
        case ("GET", "/Items/\(movie)"): return res200(jellyfin("item-movie"))
        case ("GET", "/UserItems/Resume"): return res200(jellyfin("resume"))
        case ("GET", "/Shows/NextUp"): return res200(jellyfin("nextup"))
        case ("GET", "/Shows/\(id("200"))/Episodes"): return res200(jellyfin("episodes"))
        case ("GET", "/MediaSegments/\(movie)"): return res200(jellyfin("media-segments"))
        case ("POST", "/UserPlayedItems/\(movie)"), ("DELETE", "/UserPlayedItems/\(movie)"): return res200(jellyfin("played"))
        case ("POST", "/UserFavoriteItems/\(movie)"), ("DELETE", "/UserFavoriteItems/\(movie)"): return res200(jellyfin("favorite"))
        case ("POST", "/Sessions/Playing"), ("POST", "/Sessions/Playing/Progress"), ("POST", "/Sessions/Playing/Stopped"),
             ("DELETE", "/Videos/ActiveEncodings"): return res(204)
        default: return res(404)
        }
    }
}

private func client(_ transport: FakeTransport) -> JellyfinClient { JellyfinClient(transport: transport, deviceId: "device 1", version: "9.9") }
private func session(_ transport: FakeTransport, plays: ServerPlays = ServerPlays(), libraries: [String]? = nil) -> JellyfinMediaSession {
    JellyfinMediaSession(client: client(transport), baseURL: address, token: "token-secret", userId: userId,
                         serverId: ServerKind.jellyfin.tag(serverKey), libraryKeys: libraries, route: .local, plays: plays)
}

@MainActor func jellyfinTests() async {
    jellyfinParserTests()
    await jellyfinClientTests()
    await jellyfinSessionTests()
    await jellyfinPlayTests()
    await jellyfinBudgetTests()
}

private func jellyfinParserTests() {
    eq(JellyfinParser.serverInfo(jellyfin("system-info-public")), UserServerInfo(id: serverKey, name: "Home Jellyfin", version: "12.4.0", localAddress: address), "server info")
    eq(JellyfinParser.serverInfo(#"{"Id":"a","ServerName":""}"#)?.name, "Jellyfin", "a server with no name")
    eq(JellyfinParser.users(jellyfin("users-public")), [ServerUser(id: userId, name: "alex", hasPassword: true)], "users")
    eq(JellyfinParser.signIn(jellyfin("authenticate")), UserSignIn(token: "token-secret", userId: userId, userName: "alex", serverId: serverKey), "sign-in")
    eq(JellyfinParser.libraries(jellyfin("views")), [ServerLibrary(key: id("b001"), title: "Movies", type: .movie), ServerLibrary(key: id("b002"), title: "Shows", type: .show)],
       "movie and show libraries only")
    let page = JellyfinParser.page(jellyfin("movies-page-1"))
    let film = page?.items.first
    check(page?.totalSize == 6 && film?.ratingKey == id("102") && film?.title == "Amélie" && film?.year == 2001 && film?.tmdbId == "194", "a movie")
    check(film?.durationMs == 360_000 && film?.viewOffsetMs == 60_000 && film?.viewCount == 0 && film?.lastViewedAt == 1_797_857_865, "part way through")
    check(film?.thumb?.hasPrefix("/Items/\(id("102"))/Images/Primary?tag=") == true && film?.partKey == "/Videos/\(id("102"))/stream?Static=true", "its poster and file")
    let clip = JellyfinParser.page(jellyfin("movies-page-2"))?.items.first { $0.ratingKey == id("103") }
    check(clip != nil && clip?.tmdbId == nil && clip?.year == nil && clip?.thumb == nil, "a title with no TMDB id, year or poster")
    let show = JellyfinParser.page(jellyfin("series-page"))?.items.first
    check(show?.type == .show && show?.tmdbId == "1396" && show?.partKey == nil, "a show has nothing to play itself")
    let episode = JellyfinParser.page(jellyfin("episodes"))?.items.first { $0.ratingKey == id("211") }
    check(episode?.showKey == id("200") && episode?.showTitle == "Breaking Bad" && episode?.season == 1 && episode?.episode == 1 && episode?.viewCount == 1, "an episode knows its show")
    let one = JellyfinParser.one(jellyfin("item-movie"))
    check(one?.partKey == "/Videos/\(id("105"))/stream?Static=true&MediaSourceId=\(id("105"))" && one?.summary == "A generated test clip standing in for this title.", "the title's own record")

    eq(JellyfinParser.code(jellyfin("quickconnect-initiate")), JellyfinCode(code: "868726", secret: "token-secret"), "a code and its secret")
    check(!JellyfinParser.approved(jellyfin("quickconnect-waiting")) && JellyfinParser.approved(jellyfin("quickconnect-approved")), "only an approved one is approved")
    for bad in [#"{"Code":"1"}"#, #"{"Secret":"1"}"#, "nope"] { check(JellyfinParser.code(bad) == nil, "not a code: \(bad)") }
    eq([" true\n", "false", "<html>"].map(JellyfinParser.enabled), [true, false, nil], "whether codes are offered")
    let code = JellyfinCode(code: "482913", secret: "s-secret")
    check(code.shown == "482 913" && !"\(code)".contains("secret") && !"\(code)".contains("482"), "shown in two groups; printing it shows nothing")

    eq(JellyfinParser.introSegment(jellyfin("media-segments")), IntroMarker(startMs: 30_000, endMs: 120_000), "intro")
    func segment(_ row: String) -> IntroMarker? { JellyfinParser.introSegment("{\"Items\":[\(row)]}") }
    eq(segment(#"{"Type":"Intro","StartTicks":0,"EndTicks":900000000}"#), IntroMarker(startMs: 0, endMs: 90_000), "an intro from the first second")
    for bad in ["", #"{"Type":"Outro","StartTicks":1,"EndTicks":900000000}"#, #"{"Type":"Intro","EndTicks":900000000}"#, #"{"Type":"Intro","StartTicks":0}"#,
                #"{"Type":"Intro","StartTicks":900000000,"EndTicks":900000000}"#] { check(segment(bad) == nil, "no intro: \(bad)") }

    // Nothing a server can send stops the app.
    let readers: [(String) -> Bool] = [{ JellyfinParser.code($0) != nil }, { JellyfinParser.approved($0) }, { JellyfinParser.introSegment($0) != nil }, { JellyfinParser.page($0) != nil }]
    for (i, read) in readers.enumerated() {
        for body in ["", "{", "nonsense", "null", "5", "<html></html>", #"{"Items":5}"#] { check(!read(body), "reader \(i) takes nothing from \(body)") }
        for name in ["movies-page-1", "quickconnect-approved", "media-segments"] {
            let text = jellyfin(name)
            for cut in stride(from: 1, to: text.count, by: 61) { _ = read(String(text.prefix(cut))) }
        }
    }
    eq(ServerKind.ofTag(ServerKind.jellyfin.tag(serverKey)), .jellyfin, "a tag is Jellyfin's")
    eq(ServerKind.jellyfin.tag(serverKey), "jellyfin-\(serverKey)", "and names its server")
    eq(ServerRef.label(of: "jellyfin-1:5"), "Jellyfin", "a Jellyfin title's play button")
}

private func jellyfinClientTests() async {
    let net = jellyfinServer()
    let c = client(net)
    eq(JellyfinClient.base(" https://home.example/jellyfin/ "), "https://home.example/jellyfin", "the API root is the address, a proxy's path included")
    eq(await c.server(at: "192.168.1.20"), UserServer(id: serverKey, name: "Home Jellyfin", address: address), "a server at a typed address")
    eq(net.last?.url, "\(address)/System/Info/Public", "asked at the address itself")
    eq(net.last?.timeout, 4, "and not waited for long")
    eq(net.last?.headers["Authorization"], "MediaBrowser Client=\"AerioTV\", Device=\"iOS\", DeviceId=\"device%201\", Version=\"9.9\"", "who is asking")
    check(net.last?.headers.keys.contains { $0.hasPrefix("X-Emby") } == false, "in the one form Jellyfin 12 takes")
    eq(await c.publicUsers(address)?.map(\.name), ["alex"], "users")
    eq(await c.signIn(address, userName: "alex", password: "right")?.token, "token-secret", "the right password")
    eq(bodyObject(net.last) as? [String: String], ["Username": "alex", "Pw": "right"], "sent once, in the body")
    check(await c.signIn(address, userName: "alex", password: "wrong") == nil, "a wrong one is refused")

    eq(await c.quickConnectOffered(address), true, "codes are offered")
    let code = await c.newCode(address)
    check(code?.code == "868726" && net.last?.method == "POST", "a new code")
    eq(await c.codeState(address, code!), .approved, "approved")
    eq(await c.signIn(address, code: code!)?.userName, "alex", "and traded for a sign-in")
    eq(bodyObject(net.last) as? [String: String], ["Secret": "token-secret"], "by its secret")
    check(net.requests.allSatisfy { field("Token", $0) == nil }, "before a sign-in there is no token to send")
    for (answer, state, what) in [(res200(jellyfin("quickconnect-waiting")), JellyfinCode.State.waiting, "waiting"), (res(404), .gone, "unknown"), (res(401), .gone, "refused"),
                                  (res(503), .unreachable, "busy"), (nil, .unreachable, "away"), (res200("<html>"), .waiting, "nonsense")] as [(MediaHTTPResponse?, JellyfinCode.State, String)] {
        eq(await client(FakeTransport { _ in answer }).codeState(address, code!), state, "a code: \(what)")
    }
    check(await client(FakeTransport { _ in nil }).quickConnectOffered(address) == nil, "no answer is not a no")
    check(await client(FakeTransport { _ in res(401) }).newCode(address) == nil, "a server without codes")

    // Jellyfin ends a user's earlier sign-in from a device when they sign in from it again, and the
    // app copies sign-ins: every one is a device of its own.
    let devices = jellyfinServer()
    let d = client(devices)
    for _ in 0..<2 { _ = await d.signIn(address, userName: "alex", password: "right") }
    for _ in 0..<2 { _ = await d.newCode(address) }
    let used = devices.requests.compactMap { field("DeviceId", $0) }
    check(Set(used).count == 4 && !used.contains("device%201"), "each sign-in is a new device")
    _ = await session(devices).libraries()
    eq(field("DeviceId", devices.last), "device%201", "everything else is this install")
    check(client(devices).headers(token: "a\"b").values.allSatisfy { !$0.contains("a\"b") }, "a quote cannot end a header field early")
}

private func jellyfinSessionTests() async {
    let net = jellyfinServer()
    let s = session(net)
    let movie = id("105"), fields = "fields=ProviderIds,DateCreated", extras = "enableImageTypes=Primary&imageTypeLimit=1&enableUserData=true"
    check(s.kind == .jellyfin && s.serverHasPass && s.serverId == "jellyfin-\(serverKey)", "what the session says of itself")
    eq(await s.libraries()?.count, 2, "libraries")
    eq(net.last?.url, "\(address)/UserViews?userId=\(userId)&includeExternalContent=false", "its own only")
    eq(await s.libraryPage(id("b001"), start: 0, size: 2)?.totalSize, 6, "a page")
    eq(net.last?.url, "\(address)/Items?userId=\(userId)&parentId=\(id("b001"))&recursive=true&includeItemTypes=Movie,Series&\(fields)&sortBy=SortName&sortOrder=Ascending&startIndex=0&limit=2&\(extras)",
       "only what a poster and its marks need")
    eq(await s.item(movie)?.title, "The Matrix", "one title")
    eq(await s.episodes(showKey: id("200"))?.map(\.ratingKey), ["211", "212", "213", "221"].map(id), "episodes in order")
    let deck = await s.onDeck()
    check(deck?.map(\.ratingKey) == [id("212")] && deck?.first?.viewOffsetMs == 60_000, "part way, then up next, each once")
    check(net.requests.contains { pathOf($0.url) == "/Shows/NextUp" && queryOf($0.url, "enableResumable") == "false" }, "up next leaves the part-way ones to the other list")
    check(await s.recentlyAdded(libraryKey: "lib")?.isEmpty == false, "recently added")
    check(queryOf(net.last?.url ?? "", "includeItemTypes") == "Movie,Series" && queryOf(net.last?.url ?? "", "groupItems") == "false", "movies and shows")
    eq(await s.recentEpisodes(libraryKey: "lib")?.first?.ratingKey, id("221"), "recent episodes")
    eq(queryOf(net.last?.url ?? "", "limit"), "200", "enough for a season at once")
    eq(await s.introMarker(movie)?.endMs, 120_000, "intro")
    eq(net.last?.url, "\(address)/MediaSegments/\(movie)?includeSegmentTypes=Intro", "from its segments")
    eq(await s.favorites()?.map(\.tmdbId), ["603"], "favorites")
    for (on, method) in [(true, "POST"), (false, "DELETE")] {
        check(await s.setFavorite(movie, on: on), "favorite \(on)")
        check(net.last?.method == method && net.last?.url == "\(address)/UserFavoriteItems/\(movie)?userId=\(userId)", "is a \(method)")
        check(await s.markWatched(movie, watched: on), "watched \(on)")
        check(net.last?.method == method && net.last?.url == "\(address)/UserPlayedItems/\(movie)?userId=\(userId)", "is a \(method) too")
    }
    check(net.requests.allSatisfy { field("Token", $0) == "token-secret" && !$0.url.contains("secret") }, "the token is always a header, never in an address")

    eq(s.playbackURL(partKey: "/Videos/1/stream?Static=true")?.absoluteString, "\(address)/Videos/1/stream?Static=true", "the file")
    eq(s.posterURL(thumb: "/Items/1/Images/Primary?tag=t", width: 300)?.absoluteString, "\(address)/Items/1/Images/Primary?tag=t&maxWidth=300&quality=90", "a poster")
    eq(s.posterURL(thumb: "/x", width: 1)?.absoluteString, "\(address)/x?maxWidth=1&quality=90", "a poster without a tag")
    check(s.playbackHeaders.keys.sorted() == ["Authorization"] && s.playbackHeaders["Authorization"]?.contains("Token=\"token-secret\"") == true, "sent with the token")
    if case .explain(let why)? = s.fixFor(cannotPlayHere: false, httpStatus: 401, alreadyTranscoding: false) {
        check(why.hasPrefix("Jellyfin would not play this title."), "a refusal names Jellyfin")
    } else { check(false, "401 is explained") }

    // Through its tag, keys going in are Jellyfin's own and keys coming out are global.
    let tag = ServerKind.jellyfin.tag(serverKey), tagged = TaggedSession(s)
    eq(await tagged.item("\(tag):\(movie)")?.ratingKey, "\(tag):\(movie)", "a tagged title")
    eq(pathOf(net.last?.url ?? ""), "/Items/\(movie)", "asked for by its own id")

    // An expired token, or a server that is away, is no answer and no crash.
    for net in [FakeTransport { _ in res(401) }, FakeTransport { _ in nil }] {
        let away = session(net)
        let deck = await away.onDeck(), page = await away.libraryPage("l", start: 0, size: 1), item = await away.item("1")
        check(deck == nil && page == nil && item == nil, "nothing is made up")
        check(await away.timeline("1", state: "playing", positionMs: 0, durationMs: 1) == false, "nor is a report taken")
    }
    let half = jellyfinServer { pathOf($0.url).hasSuffix("/Resume") ? res(500) : nil }
    eq(await session(half).onDeck()?.map(\.ratingKey), [id("212")], "up next alone")
}

private func jellyfinPlayTests() async {
    let plays = ServerPlays()
    let watch = jellyfinServer()
    func tell(_ state: String, _ ms: Int64) async -> Bool { await session(watch, plays: plays).timeline("1", state: state, positionMs: ms, durationMs: 60_000) }
    for (state, ms) in [("playing", 1_500), ("paused", 2_500), ("stopped", 3_500)] as [(String, Int64)] { check(await tell(state, ms), state) }
    eq(watch.requests.map { pathOf($0.url) }, ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"], "a start, progress, then a stop, across sessions")
    let bodies = watch.requests.compactMap { bodyObject($0) }
    eq(Set(bodies.compactMap { $0["PlaySessionId"] as? String }).count, 1, "all one play session")
    eq(bodies.map { ($0["PositionTicks"] as? NSNumber)?.int64Value }, [15_000_000, 25_000_000, 35_000_000], "positions in ticks")
    eq(bodies.map { $0["IsPaused"] as? Bool }, [false, true, nil], "whether it is paused")

    let late = jellyfinServer()
    check(await session(late).timeline("1", state: "stopped", positionMs: 9_000, durationMs: 1), "a stop held from before")
    eq(late.requests.map { pathOf($0.url) }, ["/Sessions/Playing", "/Sessions/Playing/Stopped"], "opens a play session to close, so 10.11 notes when it was watched")

    let converting = ServerPlays()
    let tc = jellyfinServer()
    let url = session(tc, plays: converting).transcodeURL(ratingKey: "1", maxKbps: 4_000, sessionId: "ignored")?.absoluteString
    let play = converting.of("1").id
    eq(url, "\(address)/Videos/1/master.m3u8?mediaSourceId=1&deviceId=device%201&playSessionId=\(play)&videoCodec=h264&audioCodec=aac&videoBitRate=4000000&audioBitRate=192000&maxAudioChannels=2&enableAutoStreamCopy=true",
       "a converted stream names its media source, under the play session the reports use")
    _ = await session(tc, plays: converting).timeline("1", state: "playing", positionMs: 1, durationMs: 1)
    _ = await session(tc, plays: converting).timeline("1", state: "stopped", positionMs: 2, durationMs: 1)
    eq(bodyObject(tc.requests.first)?["PlayMethod"] as? String, "Transcode", "is said to be converted")
    check(tc.last?.method == "DELETE" && tc.last?.url == "\(address)/Videos/ActiveEncodings?deviceId=device%201&playSessionId=\(play)", "and stops the server converting")

    let left = ServerPlays(), net = jellyfinServer()
    _ = session(net, plays: left).transcodeURL(ratingKey: "1", maxKbps: 4_000, sessionId: "ignored")
    await session(net, plays: left).endTranscode("1")
    eq(net.requests.map { "\($0.method) \(pathOf($0.url))" }, ["DELETE /Videos/ActiveEncodings"], "leaving before the first frame stops it too")
}

/// The same budgets as Emby's: a refresh is one list of libraries and a call per 200 titles, and a
/// second server costs what it would alone.
@MainActor private func jellyfinBudgetTests() async {
    let net = FakeTransport { req in
        let path = pathOf(req.url)
        if path == "/UserViews" { return res200(jellyfin("views")) }
        if path == "/UserItems/Resume" || path == "/Shows/NextUp" { return res200(#"{"Items":[],"TotalRecordCount":0}"#) }
        guard path == "/Items" else { return res(404) }
        let isMovie = queryOf(req.url, "parentId") == id("b001")
        let total = isMovie ? 5_000 : 1_000
        let start = Int(queryOf(req.url, "startIndex") ?? "") ?? 0
        let rows = (start..<min(total, start + (Int(queryOf(req.url, "limit") ?? "") ?? 0))).map { i in
            #"{"Id":"\#(isMovie ? "m" : "s")\#(i)","Name":"Title \#(i)","Type":"\#(isMovie ? "Movie" : "Series")","ProviderIds":{"Tmdb":"\#(i + 1)"}}"#
        }
        return res200(#"{"Items":[\#(rows.joined(separator: ","))],"TotalRecordCount":\#(total)}"#)
    }
    func counts() -> [String: Int] { Dictionary(net.requests.map { (pathOf($0.url), 1) }, uniquingKeysWith: +) }
    let one = TaggedSession(session(net))
    var lib = MultiServerLibrary()
    lib.take(await ServerLibraryReader.read(one)!)
    eq(counts(), ["/UserViews": 1, "/Items": 30], "a Jellyfin refresh asks once per page")
    check(lib.movies.count == 5_000 && lib.shows.count == 1_000, "and reads every title")
    let again = await ServerLibraryReader.read(one)!
    check(!lib.take(again), "an unchanged one changes nothing, so nothing is redrawn or written")
    let before = net.requests.count
    _ = await one.onDeck()
    eq(net.requests.count - before, 2, "Continue Watching costs Jellyfin's two lists")
}

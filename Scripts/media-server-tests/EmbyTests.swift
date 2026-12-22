// Emby's answers, calls and play sessions, against the fixtures shared with Android (fixtures/emby,
// whose README says where each shape comes from), and what a refresh costs in requests.

import Foundation

private let serverKey = "8d3c2f6a9b1e4c7d"
private func emby(_ name: String) -> String { fixtureText("emby/\(name).json") }

/// Answers every Emby call the app makes from the fixtures.
func embyServer(_ override: @escaping @Sendable (MediaHTTPRequest) -> MediaHTTPResponse? = { _ in nil }) -> FakeTransport {
    FakeTransport { req in
        if let answer = override(req) { return answer }
        let path = pathOf(req.url).replacingOccurrences(of: "/emby", with: "", options: .anchored)
        switch (req.method, path) {
        case ("GET", "/System/Info/Public"): return res200(emby("system-info-public"))
        case ("GET", "/Users/Public"): return res200(emby("users-public"))
        case ("POST", "/Users/AuthenticateByName"): return bodyObject(req)?["Pw"] as? String == "right" ? res200(emby("authenticate")) : res(401)
        case ("GET", "/Users/user-1"): return res200(emby("user"))
        case ("GET", "/Users/user-1/Views"): return res200(emby("views"))
        case ("GET", "/Users/user-1/Items"):
            if queryOf(req.url, "Filters") == "IsFavorite" { return res200(emby("favorites")) }
            if queryOf(req.url, "ParentId") == "lib-shows" { return res200(emby("series-page")) }
            return res200(emby(queryOf(req.url, "StartIndex") == "0" ? "movies-page-1" : "movies-page-2"))
        case ("GET", "/Users/user-1/Items/Resume"): return res200(emby("resume"))
        case ("GET", "/Shows/NextUp"): return res200(emby("nextup"))
        case ("GET", "/Shows/200/Episodes"): return res200(emby("episodes"))
        case ("GET", "/Users/user-1/Items/101"): return res200(emby("item-movie"))
        case ("GET", "/Users/user-1/Items/Latest"):
            return res200(emby(queryOf(req.url, "IncludeItemTypes") == "Episode" ? "latest-episodes" : "latest-movies"))
        case ("POST", "/Users/user-1/PlayedItems/101"), ("DELETE", "/Users/user-1/PlayedItems/101"): return res200(emby("played"))
        case ("POST", "/Users/user-1/FavoriteItems/101"), ("DELETE", "/Users/user-1/FavoriteItems/101"): return res200(emby("favorite"))
        case ("POST", "/Sessions/Playing"), ("POST", "/Sessions/Playing/Progress"), ("POST", "/Sessions/Playing/Stopped"),
             ("DELETE", "/Videos/ActiveEncodings"): return res(204)
        case ("GET", "/Connect/Exchange"): return res200(emby("connect-exchange"))
        default: return res(404)
        }
    }
}

private func session(_ transport: FakeTransport, plays: ServerPlays = ServerPlays(), libraries: [String]? = nil) -> EmbyMediaSession {
    EmbyMediaSession(client: EmbyClient(transport: transport, deviceId: "device 1", version: "9.9"), baseURL: "http://192.168.1.20:8096/emby",
                     token: "token-secret", userId: "user-1", serverId: ServerKind.emby.tag(serverKey), libraryKeys: libraries, route: .local, plays: plays)
}

func embyTests() async {
    embyParserTests()
    embyRulesTests()
    await embyClientTests()
    await embySessionTests()
    await embyConnectTests()
    await embyBudgetTests()
}

private func embyParserTests() {
    let info = EmbyParser.serverInfo(emby("system-info-public"))
    eq(info, UserServerInfo(id: serverKey, name: "Home Emby", version: "4.10.3.0", localAddress: "http://192.168.1.20:8096"), "server info")
    eq(EmbyParser.serverInfo(#"{"Id":"a","LocalAddress":"http://old:8096"}"#), UserServerInfo(id: "a", name: "Emby", version: nil, localAddress: "http://old:8096"),
       "an older server gives one address")
    check(EmbyParser.serverInfo(#"{"ServerName":"x"}"#) == nil, "no id, no server")
    eq(EmbyParser.users(emby("users-public")), [ServerUser(id: "user-1", name: "alex", hasPassword: true), ServerUser(id: "user-2", name: "kids", hasPassword: false)], "users")
    eq(EmbyParser.users(#"[{"Id":"1"},{"Name":"x"},5]"#), [], "rows that name nobody are skipped")
    let signIn = EmbyParser.signIn(emby("authenticate"))
    eq(signIn, UserSignIn(token: "token-secret", userId: "user-1", userName: "alex", serverId: serverKey), "sign-in")
    check(!"\(signIn!)".contains("secret"), "printing a sign-in shows no token")
    eq(EmbyParser.signIn(#"{"AccessToken":"t","User":{"Id":"u","ServerId":"s"}}"#), UserSignIn(token: "t", userId: "u", userName: "", serverId: "s"), "the user says which server")
    for bad in [#"{"AccessToken":"t"}"#, #"{"User":{"Id":"u","ServerId":"s"}}"#, #"{"AccessToken":"t","User":{"ServerId":"s"}}"#, #"{"AccessToken":"t","User":{"Id":"u"}}"#] {
        check(EmbyParser.signIn(bad) == nil, "not a sign-in: \(bad)")
    }
    eq(EmbyParser.libraries(emby("views")), [ServerLibrary(key: "lib-movies", title: "Movies", type: .movie), ServerLibrary(key: "lib-shows", title: "TV Shows", type: .show)],
       "movie and show libraries only")
    eq(EmbyParser.libraries(#"{"Items":[{"Id":"1","CollectionType":"Movies"},{"CollectionType":"movies"}]}"#), [ServerLibrary(key: "1", title: "Library", type: .movie)], "a library without a name")

    let page = EmbyParser.page(emby("movies-page-1"))
    eq(page?.totalSize, 3, "total")
    eq(page?.items.map(\.ratingKey), ["101", "102"], "movies")
    eq(page?.items.first, ServerItem(ratingKey: "101", type: .movie, title: "Arrival", year: 2016, thumb: "/Items/101/Images/Primary?tag=tag-101", summary: nil,
                                     partKey: "/Videos/101/stream?Static=true", season: nil, episode: nil, tmdbId: "329865", durationMs: 6_942_000,
                                     viewOffsetMs: 1_200_000, viewCount: 0, lastViewedAt: 1_797_625_800, addedAt: 1_793_642_400), "a movie part way through")
    check(page?.items.last?.viewCount == 2 && page?.items.last?.viewOffsetMs == 0 && page?.items.last?.title == "Amélie", "a watched movie")
    check(EmbyParser.page(emby("movies-page-2"))?.items.first.map { $0.tmdbId == nil && $0.year == nil } == true, "a home video has no TMDB id or year")
    let show = EmbyParser.page(emby("series-page"))?.items.first
    check(show?.type == .show && show?.partKey == nil && show?.tmdbId == "1396", "a show has nothing to play itself")
    let one = EmbyParser.one(emby("item-movie"))
    eq(one?.partKey, "/Videos/101/stream?Static=true&MediaSourceId=ms-101", "the title's own record names the file")
    check(one?.summary?.hasPrefix("A linguist") == true, "and its plot")
    let ep = EmbyParser.list(emby("latest-episodes"))?.first
    check(ep?.season == 1 && ep?.episode == 3 && ep?.showKey == "200" && ep?.showTitle == "Breaking Bad" && ep?.showThumb == "/Items/200/Images/Primary?tag=tag-200", "an episode knows its show")
    eq(EmbyParser.intro(emby("item-movie")), IntroMarker(startMs: 30_000, endMs: 120_000), "intro from the chapters")
    eq(EmbyParser.intro(#"{"MediaSources":[{"Chapters":[{"MarkerType":"IntroStart","StartPositionTicks":10000},{"MarkerType":"IntroEnd","StartPositionTicks":30000}]}]}"#),
       IntroMarker(startMs: 1, endMs: 3), "or from the file's")
    check(EmbyParser.intro(#"{"Chapters":[{"MarkerType":"IntroStart","StartPositionTicks":5},{"MarkerType":"IntroEnd","StartPositionTicks":5}]}"#) == nil, "an empty intro is none")
    check(EmbyParser.intro(#"{"Chapters":[{"MarkerType":"IntroStart","StartPositionTicks":5}]}"#) == nil, "nor is half of one")
    eq(EmbyParser.userName(emby("user")), "alex", "a user's name")

    let odd = EmbyParser.list(##"[{"Type":"Movie","Id":"a b","Name":"Odd","ProductionYear":"1999","RunTimeTicks":"600000000","ProviderIds":{"TMDB":" "},"ImageTags":{"Primary":"x&y"},"UserData":{"Played":true}},{"Type":"Movie","Id":"1"},{"Type":"Movie","Name":"x"},{"Type":"BoxSet","Id":"2","Name":"Set"},{"Type":"Episode","Id":"3","Name":"Loose"},null]"##)
    eq(odd?.map(\.ratingKey), ["a b", "3"], "rows missing what is needed are skipped")
    check(odd?.first?.year == 1999 && odd?.first?.durationMs == 60_000 && odd?.first?.tmdbId == nil && odd?.first?.viewCount == 1, "numbers sent as text, a blank id, a watched title without a count")
    eq(odd?.first?.thumb, "/Items/a%20b/Images/Primary?tag=x%26y", "ids and tags are encoded in addresses")
    check(odd?.last?.showKey == nil && odd?.last?.showThumb == nil, "an episode that names no show")

    eq(EmbyParser.seconds("1970-01-02T00:00:00Z"), 86_400, "a date without decimals")
    eq(EmbyParser.seconds("2026-12-19T21:00:00.0000000Z"), 1_797_714_000, "seven decimals")
    eq(EmbyParser.seconds("2024-02-29T12:00:00+02:00"), 1_709_200_800, "an offset east, on a leap day")
    eq(EmbyParser.seconds("2024-02-29T08:00:00-02:00"), 1_709_200_800, "and west")
    for bad in [nil, "", "0001-01-01T00:00:00.0000000Z", "2026-12-19", "2026-13-19T21:00:00Z", "2026-12-19T25:00:00Z", "2026-1x-19T21:00:00Z", "2026-12-19T21:00:00.123",
                "2026-12-19T21:00:00x", "2026-12-19T21:00:00+2", "2026-12-19 21:00:00Z"] as [String?] {
        eq(EmbyParser.seconds(bad), 0, "no date: \(bad ?? "nil")")
    }
    let formatter = ISO8601DateFormatter()
    for day in stride(from: 0, to: 40_000, by: 97) {
        let at = Int64(day) * 86_400 + 12_345
        eq(EmbyParser.seconds(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(at)))), at, "the same date as the system reads")
    }

    // Nothing a server can send stops the app: cut short, the wrong shape, or not JSON at all.
    let readers: [(String) -> Bool] = [
        { EmbyParser.serverInfo($0) != nil }, { EmbyParser.users($0) != nil }, { EmbyParser.signIn($0) != nil }, { EmbyParser.libraries($0) != nil },
        { EmbyParser.page($0) != nil }, { EmbyParser.list($0) != nil }, { EmbyParser.one($0) != nil }, { EmbyParser.intro($0) != nil }, { EmbyParser.userName($0) != nil },
        { EmbyParser.pinCreated($0) != nil }, { EmbyParser.pinExchanged($0) != nil }, { EmbyParser.connectServers($0) != nil }, { EmbyParser.connectExchanged($0) != nil },
    ]
    for (i, read) in readers.enumerated() {
        for body in ["", "{", "nonsense", "null", "5", #""text""#, "<html></html>", #"{"Items":5}"#] { check(!read(body), "reader \(i) takes nothing from \(body)") }
        for name in ["movies-page-1", "authenticate", "users-public", "connect-servers", "item-movie"] {
            let text = emby(name)
            for cut in stride(from: 1, to: text.count, by: 61) { _ = read(String(text.prefix(cut))) }
        }
    }
    for huge in ["1e400", "-1e400", "1e30", "99999999999999999999"] {
        check(EmbyParser.list(#"[{"Type":"Movie","Id":"1","Name":"x","RunTimeTicks":"\#(huge)"}]"#)?.count == 1, "a number out of range is no crash: \(huge)")
    }
}

private func embyRulesTests() {
    eq(ServerKind.emby.tag("8D3C-2f:6/a"), "emby-8d3c-2f6a", "a tag holds letters, digits and dashes")
    eq(ServerKind.ofTag(ServerKind.emby.tag(serverKey)), .emby, "and is Emby's")

    for (typed, address) in [
        ("192.168.1.20", "http://192.168.1.20:8096"), (" 192.168.1.20:8920/ ", "http://192.168.1.20:8920"), ("http://nas.local", "http://nas.local"),
        ("https://emby.example.com/", "https://emby.example.com"), ("HTTPS://emby.example.com/emby/", "https://emby.example.com"),
        ("https://example.com/media/Emby", "https://example.com/media"), ("[fd00::1]", "http://[fd00::1]:8096"), ("nas", "http://nas:8096"),
        ("http://user:pass@nas:1", "http://nas:1"),
    ] { eq(ServerAddress.normalize(typed, root: EmbyClient.root), address, "address typed as \(typed)") }
    eq(ServerAddress.normalize("http://[fd00::5]:8096/", root: EmbyClient.root), "http://[fd00::5]:8096", "an IPv6 address keeps its brackets")
    eq(EmbyParser.page(#"{"Items":[]}"#), ServerPage(items: [], totalSize: 0), "a page with no total counts what it holds")
    eq(EmbyParser.connectServers(#"[{"SystemId":"s","AccessKey":"k","Url":"https://e.example.test"}]"#)?.first?.name, "Emby", "a server with no name")
    for bad in ["", "   ", "/", "ftp://nas", "my server", "http://", "/emby"] { check(ServerAddress.normalize(bad, root: EmbyClient.root) == nil, "not an address: \(bad)") }
    eq(EmbyClient.base("http://nas:8096/"), "http://nas:8096/emby", "the API root")
    eq(EmbyClient.base("http://nas:8096/Emby"), "http://nas:8096/Emby", "given with the root")

    for home in ["http://192.168.1.20:8096", "http://10.0.0.2", "http://172.16.0.1", "http://172.31.9.9", "http://127.0.0.1", "http://169.254.1.1", "http://localhost:1",
                 "http://nas.local", "http://[fd12::1]:8096", "http://[fe80::1]", "http://[::1]"] { eq(ServerPlayback.route(home), .local, "\(home) is at home") }
    for away in ["https://emby.example.com", "http://172.32.0.1", "http://8.8.8.8", "http://192.169.1.1", "http://10.0.0", "http://10.0.0.999", "http://10.example.com",
                 "http://[2001:db8::1]", "http://[::2]", "nonsense", ""] { eq(ServerPlayback.route(away), .remote, "\(away) is away") }

    if case .explain(let why)? = ServerPlayback.fixFor(.emby, cannotPlayHere: true, httpStatus: 403, alreadyTranscoding: false) {
        check(why.hasPrefix("Emby would not play this title."), "a refusal is explained")
    } else { check(false, "403 is explained") }
    check(ServerPlayback.fixFor(.emby, cannotPlayHere: false, httpStatus: 401, alreadyTranscoding: true) != nil, "401 too, whatever was tried")
    eq(ServerPlayback.fixFor(.emby, cannotPlayHere: true, httpStatus: 0, alreadyTranscoding: false), .useTranscode, "a format this device cannot play")
    check(ServerPlayback.fixFor(.emby, cannotPlayHere: true, httpStatus: 0, alreadyTranscoding: true) == nil, "is converted once")
    check(ServerPlayback.fixFor(.emby, cannotPlayHere: false, httpStatus: 500, alreadyTranscoding: false) == nil, "a network failure is not one")
}

private func embyClientTests() async {
    let net = embyServer()
    let client = EmbyClient(transport: net, deviceId: "device 1", version: "9.9")
    eq(await client.server(at: "192.168.1.20"), UserServer(id: serverKey, name: "Home Emby", address: "http://192.168.1.20:8096"), "a server at a typed address")
    eq(net.last?.url, "http://192.168.1.20:8096/emby/System/Info/Public", "asked at the API root")
    eq(net.last?.timeout, 4, "and not waited for long")
    check(net.last?.headers["X-Emby-Token"] == nil, "before a sign-in there is no token to send")
    eq(net.last?.headers["X-Emby-Authorization"], "MediaBrowser Client=\"AerioTV\", Device=\"iOS\", DeviceId=\"device%201\", Version=\"9.9\"", "who is asking")
    let asked = net.requests.count
    check(await client.server(at: "not an address") == nil && net.requests.count == asked, "nothing is asked of something that is no address")
    eq(await client.publicUsers("http://192.168.1.20:8096")?.map(\.name), ["alex", "kids"], "the server's users")
    eq(await client.signIn("http://192.168.1.20:8096", userName: "alex", password: "right")?.token, "token-secret", "the right password")
    eq(bodyObject(net.last) as? [String: String], ["Username": "alex", "Pw": "right"], "sent once, in the body")
    check(await client.signIn("http://192.168.1.20:8096", userName: "alex", password: "wrong") == nil, "a wrong one is refused")

    let connect = EmbyParser.connectServers(emby("connect-servers"))!
    let account = EmbyConnectAccount(userId: "connect-user-7", token: "connect-token-secret")
    let before = net.requests.count
    let joined = await client.join(connect[0], account: account)
    eq(joined?.server, UserServer(id: serverKey, name: "Home Emby", address: "http://192.168.1.20:8096"), "joined at home")
    eq(joined?.signIn, UserSignIn(token: "server-token-secret", userId: "user-1", userName: "alex", serverId: serverKey), "with the server's own token")
    let calls = net.requests.dropFirst(before)
    eq(calls.map { pathOf($0.url) }, ["/emby/System/Info/Public", "/emby/Connect/Exchange", "/emby/Users/user-1"], "asked who it is before any key is sent")
    eq(calls.map { $0.headers["X-Emby-Token"] }, [nil, "access-key-secret", "server-token-secret"], "each key where it belongs")

    let away = embyServer { $0.url.hasPrefix("http://192.168.1.20") ? res(500) : nil }
    eq(await EmbyClient(transport: away, deviceId: "d", version: "1").join(connect[0], account: account)?.server.address, "https://emby.example.net:8920", "away from home when home is silent")
    let other = embyServer { pathOf($0.url).hasSuffix("/Public") ? res200(#"{"Id":"someone-else"}"#) : nil }
    check(await EmbyClient(transport: other, deviceId: "d", version: "1").join(connect[0], account: account) == nil, "another server at the address is not joined")
    check(!other.requests.contains { $0.headers["X-Emby-Token"] != nil }, "and is sent no key")
    let refuses = embyServer { pathOf($0.url).hasSuffix("/Exchange") ? res(401) : nil }
    check(await EmbyClient(transport: refuses, deviceId: "d", version: "1").join(connect[0], account: account) == nil, "a server that refuses the key")
    let nameless = embyServer { pathOf($0.url).hasSuffix("/Users/user-1") ? res(500) : nil }
    eq(await EmbyClient(transport: nameless, deviceId: "d", version: "1").join(connect[0], account: account)?.signIn.userName, "", "no name is no obstacle")
}

private func embySessionTests() async {
    let net = embyServer()
    let s = session(net)
    let root = "http://192.168.1.20:8096/emby"
    let fields = "ProviderIds,DateCreated,ProductionYear,UserDataPlayCount,UserDataLastPlayedDate"
    check(s.kind == .emby && s.serverHasPass && s.serverId == "emby-\(serverKey)", "what the session says of itself")
    eq(await s.libraries()?.count, 2, "libraries")
    eq(await s.libraryPage("lib-movies", start: 0, size: 2)?.items.count, 2, "a page")
    eq(net.last?.url, "\(root)/Users/user-1/Items?ParentId=lib-movies&Recursive=true&IncludeItemTypes=Movie,Series&Fields=\(fields)&SortBy=SortName&SortOrder=Ascending&StartIndex=0&Limit=2&EnableImageTypes=Primary&ImageTypeLimit=1&EnableUserData=true",
       "only what a poster and its marks need")
    eq(await s.item("101")?.title, "Arrival", "one title")
    eq(queryOf(net.last?.url ?? "", "Fields"), "\(fields),MediaSources,Overview", "with its file and plot")
    eq(await s.episodes(showKey: "200")?.map(\.ratingKey), ["299", "211", "212"], "episodes in order")
    eq(await s.onDeck()?.map(\.ratingKey), ["212", "213"], "part way, then up next, each once")
    eq(await s.recentlyAdded(libraryKey: "lib-movies")?.map(\.ratingKey), ["104"], "recently added")
    eq(await s.recentEpisodes(libraryKey: "lib-shows")?.map(\.ratingKey), ["213"], "recent episodes")
    eq(queryOf(net.last?.url ?? "", "Limit"), "200", "enough for a season at once")
    eq(await s.introMarker("101")?.endMs, 120_000, "intro")
    eq(await s.favorites()?.map(\.ratingKey), ["101", "102"], "favorites")
    check(await s.setFavorite("101", on: true), "favorite on")
    check(net.last?.method == "POST" && net.last?.url == "\(root)/Users/user-1/FavoriteItems/101", "is a POST")
    check(await s.setFavorite("101", on: false), "favorite off")
    eq(net.last?.method, "DELETE", "is a DELETE")
    check(await s.markWatched("101", watched: true), "watched")
    check(net.last?.method == "POST" && net.last?.url == "\(root)/Users/user-1/PlayedItems/101", "is a POST")
    check(await s.markWatched("101", watched: false), "unwatched")
    eq(net.last?.method, "DELETE", "is a DELETE")
    check(net.requests.allSatisfy { $0.headers["X-Emby-Token"] == "token-secret" && !$0.url.contains("secret") }, "the token is always a header, never in an address")

    eq(s.playbackURL(partKey: "/Videos/101/stream?Static=true")?.absoluteString, "\(root)/Videos/101/stream?Static=true", "the file")
    eq(s.posterURL(thumb: "/Items/101/Images/Primary?tag=t", width: 300)?.absoluteString, "\(root)/Items/101/Images/Primary?tag=t&MaxWidth=300&Quality=90", "a poster")
    eq(s.posterURL(thumb: "/x", width: 1)?.absoluteString, "\(root)/x?MaxWidth=1&Quality=90", "a poster without a tag")
    eq(s.playbackHeaders["X-Emby-Token"], "token-secret", "sent with the token")
    eq(s.fixFor(cannotPlayHere: true, httpStatus: 0, alreadyTranscoding: false), .useTranscode, "fixes")

    // One deck list alone still gives what it has; neither is no answer.
    let half = embyServer { pathOf($0.url).hasSuffix("/Resume") ? res(500) : nil }
    eq(await session(half).onDeck()?.map(\.ratingKey), ["213"], "up next alone")
    let other = embyServer { pathOf($0.url).hasSuffix("/NextUp") ? res(500) : nil }
    eq(await session(other).onDeck()?.map(\.ratingKey), ["212", "213"], "part way alone")
    let none = FakeTransport { _ in nil }
    check(await session(none).onDeck() == nil, "neither")
    check(await session(none).libraries() == nil, "a silent server")

    // MARK: Play sessions

    let plays = ServerPlays()
    let watch = embyServer()
    func tell(_ state: String, _ ms: Int64) async -> Bool { await session(watch, plays: plays).timeline("101", state: state, positionMs: ms, durationMs: 6_942_000) }
    check(await tell("playing", 1_000), "playing")
    check(await tell("paused", 2_000), "paused")
    check(await tell("playing", 3_000), "playing again")
    check(await tell("stopped", 4_000), "stopped")
    eq(watch.requests.map { pathOf($0.url) }, ["/emby/Sessions/Playing", "/emby/Sessions/Playing/Progress", "/emby/Sessions/Playing/Progress", "/emby/Sessions/Playing/Stopped"],
       "a start, progress, then a stop, across sessions")
    let bodies = watch.requests.compactMap { bodyObject($0) }
    eq(Set(bodies.compactMap { $0["PlaySessionId"] as? String }).count, 1, "all one play session")
    eq(bodies.map { ($0["PositionTicks"] as? NSNumber)?.int64Value }, [10_000_000, 20_000_000, 30_000_000, 40_000_000], "positions in ticks")
    eq(bodies.map { $0["EventName"] as? String }, [nil, "Pause", "TimeUpdate", nil], "what happened")
    eq(bodies.map { $0["IsPaused"] as? Bool }, [false, true, false, nil], "whether it is paused")
    check(bodies.allSatisfy { $0["ItemId"] as? String == "101" && $0["PlayMethod"] as? String == "DirectPlay" }, "which title, played as it is")
    check(await tell("playing", 5_000), "played again")
    check(bodyObject(watch.last)?["PlaySessionId"] as? String != bodies[0]["PlaySessionId"] as? String, "is a new play session")

    let late = embyServer()
    check(await session(late).timeline("101", state: "stopped", positionMs: 9_000, durationMs: 1), "a stop held from before")
    eq(late.requests.map { pathOf($0.url) }, ["/emby/Sessions/Playing", "/emby/Sessions/Playing/Stopped"], "opens a play session to close")
    eq(bodyObject(late.requests.first)?["IsPaused"] as? Bool, true, "without seeming to play")
    let refusing = embyServer { pathOf($0.url).hasSuffix("/Playing") ? res(500) : nil }
    check(await session(refusing).timeline("101", state: "stopped", positionMs: 9_000, durationMs: 1) == false, "or fails")
    eq(refusing.requests.count, 1, "and is not half said")
    check(await session(refusing).timeline("101", state: "playing", positionMs: 9_000, durationMs: 1) == false, "a start that fails")
    let stuck = embyServer { pathOf($0.url).hasSuffix("/Stopped") ? res(500) : nil }
    let kept = ServerPlays()
    let id = kept.of("101").id
    check(await session(stuck, plays: kept).timeline("101", state: "stopped", positionMs: 9_000, durationMs: 1) == false, "a stop that fails")
    eq(kept.of("101").id, id, "keeps the play session for the next try")

    let converting = ServerPlays()
    let tc = embyServer()
    let address = session(tc, plays: converting).transcodeURL(ratingKey: "101", maxKbps: 4_000, sessionId: "ignored")?.absoluteString ?? ""
    eq(address, "\(root)/Videos/101/master.m3u8?DeviceId=device%201&PlaySessionId=\(converting.of("101").id)&VideoCodec=h264&AudioCodec=aac&VideoBitRate=4000000&AudioBitRate=192000&MaxAudioChannels=2&EnableAutoStreamCopy=true",
       "a converted stream, under the play session the reports use")
    _ = await session(tc, plays: converting).timeline("101", state: "playing", positionMs: 1, durationMs: 1)
    let playId = converting.of("101").id
    _ = await session(tc, plays: converting).timeline("101", state: "stopped", positionMs: 2, durationMs: 1)
    eq(bodyObject(tc.requests.first)?["PlayMethod"] as? String, "Transcode", "is said to be converted")
    check(tc.last?.method == "DELETE" && tc.last?.url == "\(root)/Videos/ActiveEncodings?DeviceId=device%201&PlaySessionId=\(playId)", "and stops the server converting")

    // Another quality, or leaving before anything played.
    let swapped = ServerPlays(), wire = embyServer()
    let tagged = TaggedSession(session(wire, plays: swapped))
    await tagged.endTranscode("emby-abc:101")
    eq(wire.requests.count, 0, "nothing converting, nothing to stop")
    _ = tagged.transcodeURL(ratingKey: "emby-abc:101", maxKbps: 4_000, sessionId: "ignored")
    let same = swapped.of("101").id
    await tagged.endTranscode("emby-abc:101")
    await tagged.endTranscode("emby-abc:101")
    eq(wire.requests.map(\.method), ["DELETE"], "the conversion is stopped, once")
    check(wire.last?.url.hasSuffix("PlaySessionId=\(same)") == true && swapped.of("101") == ServerPlays.Play(id: same), "and the play session goes on, no longer converting")
}

private func embyConnectTests() async {
    let state = Counter()
    let net = FakeTransport { req in
        switch (req.method, pathOf(req.url)) {
        case ("POST", "/service/pin"): return res200(emby("connect-pin-created"))
        case ("GET", "/service/pin"):
            state.bump()
            switch state.value {
            case 1: return res200(emby("connect-pin-waiting"))
            case 2: return res200(emby("connect-pin-confirmed"))
            case 3: return res200(emby("connect-pin-expired"))
            default: return nil
            }
        case ("POST", "/service/pin/authenticate"): return res200(emby("connect-pin-authenticate"))
        case ("GET", "/service/servers"): return res200(emby("connect-servers"))
        default: return res(404)
        }
    }
    let connect = EmbyConnect(transport: net, deviceId: "device-1", version: "9.9")
    let pin = await connect.createPin()
    eq(pin, EmbyPin(code: "48213", deviceId: "device-1"), "a code")
    eq(net.last?.body.map { String(decoding: $0, as: UTF8.self) }, "deviceId=device-1", "asked for as a form")
    eq(net.last?.headers["Content-Type"], "application/x-www-form-urlencoded", "said to be one")
    eq(net.last?.headers["X-Application"], "AerioTV/9.9", "by this app")
    eq(await connect.check(pin!), .waiting, "not entered yet")
    eq(net.last?.url, "https://connect.emby.media/service/pin?deviceId=device-1&pin=48213", "asked about")
    eq(await connect.check(pin!), .confirmed, "entered")
    eq(await connect.check(pin!), .expired, "too late")
    check(await connect.check(pin!) == nil, "no answer is not an expired code")
    let account = await connect.account(pin!)
    eq(account, EmbyConnectAccount(userId: "connect-user-7", token: "connect-token-secret"), "the account")
    eq(net.last?.body.map { String(decoding: $0, as: UTF8.self) }, "deviceId=device-1&pin=48213", "for the code")
    let servers = await connect.servers(account!)
    eq(servers?.map(\.name), ["Home Emby", "Cabin"], "its servers, but not one without an address")
    eq(net.last?.headers["X-Connect-UserToken"], "connect-token-secret", "with the account's token in a header")
    check(net.requests.allSatisfy { !$0.url.contains("secret") }, "and never in an address")
    check(!"\(account!)".contains("secret") && !"\(servers!)".contains("access-key"), "printing them shows no key")
}

/// Exact request counts, as Android's EmbyBudgetsTest holds them: a refresh is one list of
/// libraries and a call per 200 titles, and two servers cost what each alone would.
@MainActor private func embyBudgetTests() async {
    func library(movies: Int, shows: Int) -> FakeTransport {
        FakeTransport { req in
            let path = pathOf(req.url)
            if path.hasSuffix("/Views") { return res200(emby("views")) }
            if path.hasSuffix("/Resume") || path.hasSuffix("/NextUp") { return res200(#"{"Items":[],"TotalRecordCount":0}"#) }
            guard path.hasSuffix("/Items") else { return res(404) }
            let isMovie = queryOf(req.url, "ParentId") == "lib-movies"
            let total = isMovie ? movies : shows
            let start = Int(queryOf(req.url, "StartIndex") ?? "") ?? 0
            let end = min(total, start + (Int(queryOf(req.url, "Limit") ?? "") ?? 0))
            let rows = (start..<max(start, end)).map { i in
                #"{"Id":"\#(isMovie ? "m" : "s")\#(i)","Name":"Title \#(i)","Type":"\#(isMovie ? "Movie" : "Series")","ProviderIds":{"Tmdb":"\#(i + 1)"}}"#
            }
            return res200(#"{"Items":[\#(rows.joined(separator: ","))],"TotalRecordCount":\#(total)}"#)
        }
    }
    func counts(_ net: FakeTransport) -> [String: Int] {
        Dictionary(net.requests.map { (pathOf($0.url).split(separator: "/").last.map(String.init) ?? "", 1) }, uniquingKeysWith: +)
    }
    let net = library(movies: 5_000, shows: 1_000)
    let one = TaggedSession(session(net))
    var lib = MultiServerLibrary()
    lib.take(await ServerLibraryReader.read(one)!)
    eq(counts(net), ["Views": 1, "Items": 30], "an Emby refresh asks once per page")
    check(lib.movies.count == 5_000 && lib.shows.count == 1_000, "and reads every title")
    let firstCost = net.requests.count
    let again = await ServerLibraryReader.read(one)!
    eq(net.requests.count - firstCost, 31, "an unchanged one reads the pages again")
    check(!lib.take(again), "and changes nothing, so nothing is redrawn or written")

    let small = library(movies: 400, shows: 0)
    let plex = FakeServer(movies: (0..<400).map { aMovie("\($0)", tmdb: "\($0 + 1)") })
    let sessions = [ServerKind.emby.tag(serverKey): TaggedSession(session(small)), "plex": TaggedSession(plex)]
    var both = MultiServerLibrary()
    await ServerLibraryReader.each(Array(sessions.keys), session: { sessions[$0] }) { await ServerLibraryReader.read($0) } take: { _, rows in both.take(rows) }
    eq(counts(small), ["Views": 1, "Items": 3], "Emby beside Plex costs what it costs alone")
    eq(plex.calls, ["libraries", "page m 0", "page m 200", "page s 0"], "and so does Plex")
    check(both.movies.count == 400 && both.movies[0].ratingKey == "emby-\(serverKey):m0", "titles on both are listed once")
    let deckNet = library(movies: 0, shows: 0)
    _ = await TaggedSession(session(deckNet)).onDeck()
    eq(counts(deckNet), ["Resume": 1, "NextUp": 1], "Continue Watching costs Emby's two lists")
}

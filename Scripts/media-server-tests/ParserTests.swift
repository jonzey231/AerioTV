// How the Plex and Seerr readers cope with what real servers send: numbers as text, flags as
// 1/0/"true", missing containers, wrong types and empty pages. A bad row is skipped, never fatal.

import Foundation

func parserRobustnessTests() {
    // MARK: Plex sign-in answers
    eq(PlexParser.pin(#"{"id":"42","code":"ABCD"}"#), PlexPin(id: 42, code: "ABCD"), "pin: id as text")
    eq(PlexParser.pin(#"{"id":42,"code":1234}"#), PlexPin(id: 42, code: "1234"), "pin: code as a number")
    check(PlexParser.pin(#"{"id":true,"code":"A"}"#) == nil, "pin: a flag is not an id")
    check(PlexParser.pin(#"{"id":42}"#) == nil, "pin: no code")
    check(PlexParser.pin(#"{"id":42,"code":"  "}"#) == nil, "pin: a blank code")
    check(PlexParser.pin("[1,2]") == nil, "pin: an array")
    check(PlexParser.pin("") == nil, "pin: empty body")
    check(PlexParser.pinToken(#"{"authToken":"   "}"#) == nil, "pin token: blank")
    check(PlexParser.pinToken("null") == nil, "pin token: null body")
    eq(PlexParser.account(#"{"title":"T","username":"u"}"#)?.name, "T", "account: title before username")
    eq(PlexParser.account(#"{"username":"u","subscription":{"active":"1"}}"#)?.subscriptionActive, true, "account: active as \"1\"")
    eq(PlexParser.account(#"{"username":"u","subscription":{"active":"TRUE"}}"#)?.subscriptionActive, true, "account: active as \"TRUE\"")
    eq(PlexParser.account(#"{"username":"u","subscription":{"active":0}}"#)?.subscriptionActive, false, "account: active as 0")
    eq(PlexParser.account(#"{"username":"u","subscription":"active"}"#)?.subscriptionActive, false, "account: subscription of the wrong type")
    check(PlexParser.account(#"{"email":"x@example.test"}"#) == nil, "account: no name at all")
    check(PlexParser.account("garbage") == nil, "account: not JSON")

    // MARK: Plex servers
    let odd = """
    [{"name":"A","provides":" client , server ","clientIdentifier":"a","accessToken":"t","owned":"1",
      "connections":[{"uri":"https://a:32400","local":"true","relay":1},{"local":true},"not an object"]},
     {"provides":"server","clientIdentifier":7,"accessToken":"t","connections":[{"uri":"https://b"}]},
     {"name":"NoToken","provides":"server","clientIdentifier":"c","connections":[{"uri":"https://c"}]},
     {"name":"NoId","provides":"server","accessToken":"t","connections":[{"uri":"https://d"}]},
     {"name":"NoProvides","clientIdentifier":"e","accessToken":"t","connections":[{"uri":"https://e"}]},
     {"name":"Serverish","provides":"servers","clientIdentifier":"f","accessToken":"t","connections":[{"uri":"https://f"}]},
     "a string", 12, null]
    """
    let oddServers = PlexParser.servers(odd) ?? []
    eq(oddServers.map(\.id), ["a", "7"], "servers: the ones with an id, a token and an address")
    eq(oddServers.first?.connections, [PlexConnection(uri: "https://a:32400", local: true, relay: true)], "servers: flags as text and numbers")
    eq(oddServers.first?.owned, true, "servers: owned as \"1\"")
    eq(oddServers.last?.name, "Server", "servers: a missing name")
    check(PlexParser.servers("not json") == nil, "servers: not JSON is no answer")
    check(PlexParser.servers("[]")?.isEmpty == true, "servers: none")

    // MARK: Plex containers
    check(!PlexParser.serverHasPass(#"{"myPlexSubscription":true}"#), "pass: outside the container is not read")
    check(!PlexParser.serverHasPass("garbage"), "pass: not JSON")
    check(PlexParser.serverHasPass(#"{"MediaContainer":{"myPlexSubscription":1}}"#), "pass: 1")
    check(!PlexParser.serverHasPass(#"{"MediaContainer":{"myPlexSubscription":"0"}}"#), "pass: \"0\"")
    let oddLibs = PlexParser.libraries(#"{"MediaContainer":{"Directory":[{"key":5,"type":"movie"},{"type":"show","title":"No key"},{"key":"6","type":"photo"},"x"]}}"#)
    eq(oddLibs, [ServerLibrary(key: "5", title: "Library", type: .movie)], "libraries: a numeric key, a missing title")
    check(PlexParser.libraries(#"{"Directory":[{"key":"1","type":"movie"}]}"#).isEmpty, "libraries: no container")
    check(PlexParser.libraries(#"{"MediaContainer":{"Directory":{"key":"1","type":"movie"}}}"#).isEmpty, "libraries: a directory that is not a list")
    eq(ServerLibrary(key: "9", title: "T", type: .show).id, "9", "a library's id is its key")

    check(PlexParser.page(#"{"Metadata":[]}"#) == nil, "page: no container")
    check(PlexParser.page("") == nil, "page: empty body")
    eq(PlexParser.page(#"{"MediaContainer":{"Metadata":"oops"}}"#)?.items.count, 0, "page: metadata of the wrong type")
    eq(PlexParser.page(#"{"MediaContainer":{"size":"3","Metadata":[]}}"#)?.totalSize, 3, "page: size as text")
    eq(PlexParser.page(#"{"MediaContainer":{"Metadata":[{"ratingKey":1,"type":"movie","title":"A"}]}}"#)?.totalSize, 1, "page: total from the rows")
    let oddPage = PlexParser.page("""
    {"MediaContainer":{"totalSize":2,"Metadata":[
     {"ratingKey":101,"type":"movie","title":"A","year":"2021","duration":"9300000.0","viewCount":true,"addedAt":1.7e9,
      "Media":[{"Part":[{"id":1}]},{"Part":[{"key":"/library/parts/2/b.mkv"},{"key":"/library/parts/3/c.mkv"}]}],
      "Guid":[{"id":"tvdb://1"}],"parentIndex":3,"index":4,"grandparentTitle":"Not a show"},
     {"ratingKey":"102","type":"episode","title":"B","parentIndex":"2","index":"7","grandparentRatingKey":55,"grandparentThumb":"/t"},
     {"ratingKey":"103","type":"season","title":"Season 1"},
     {"ratingKey":"104","type":"movie","title":"   "},
     {"ratingKey":"105","type":"movie","title":"C","thumb":"","summary":"   "}
    ]}}
    """)
    eq(oddPage?.items.map(\.ratingKey), ["101", "102", "105"], "page: seasons and blank titles skipped")
    let a = oddPage?.items.first
    eq(a?.year, 2021, "page: year as text")
    eq(a?.durationMs, 9_300_000, "page: a duration with a fraction")
    eq(a?.viewCount, 0, "page: a flag is not a count")
    eq(a?.addedAt, 1_700_000_000, "page: a time in exponent form")
    eq(a?.partKey, "/library/parts/2/b.mkv", "page: the first part that has a key")
    eq(a?.tmdbId, nil, "page: no TMDB id among the ids")
    eq(a?.season, nil, "page: a movie has no season")
    eq(a?.episode, nil, "page: a movie has no episode number")
    eq(a?.showTitle, nil, "page: a movie has no show")
    let b = oddPage?.items[1]
    eq(b?.season, 2, "page: season as text")
    eq(b?.episode, 7, "page: episode as text")
    eq(b?.showKey, "55", "page: show key as a number")
    eq(b?.showThumb, "/t", "page: show art")
    eq(b?.partKey, nil, "page: an episode with no file")
    eq(oddPage?.items.last?.thumb, nil, "page: an empty thumb")
    eq(oddPage?.items.last?.summary, nil, "page: a blank summary")

    check(PlexParser.intro(#"{"MediaContainer":{"Metadata":[{"Marker":[{"type":"intro","startTimeOffset":"5000","endTimeOffset":"65000"}]}]}}"#)
          == IntroMarker(startMs: 5000, endMs: 65000), "intro: offsets as text")
    check(PlexParser.intro(#"{"MediaContainer":{"Metadata":[{"Marker":[{"type":"intro","startTimeOffset":5000}]}]}}"#) == nil, "intro: no end")
    check(PlexParser.intro(#"{"MediaContainer":{"Metadata":[{"Marker":[{"type":"intro","startTimeOffset":5,"endTimeOffset":5}]}]}}"#) == nil, "intro: no length")
    eq(PlexParser.intro(#"{"MediaContainer":{"Metadata":[{"title":"x"},{"Marker":[{"type":"intro","startTimeOffset":1,"endTimeOffset":9}]}]}}"#),
       IntroMarker(startMs: 1, endMs: 9), "intro: on a later row")
    check(PlexParser.intro("garbage") == nil, "intro: not JSON")

    eq(PlexParser.watchlist(#"{"MediaContainer":{"Metadata":[{"guid":"/","type":"movie","title":"A"},{"ratingKey":"k","type":"show"},{"ratingKey":7,"type":"show","title":"B","year":"x"}]}}"#)
       .map(\.discoverKey), ["7"], "watchlist: a key from an empty guid or a missing title is skipped")
    eq(PlexParser.watchlist(#"[{"Metadata":[{"ratingKey":"k","type":"movie","title":"A"}]}]"#).map(\.title), ["A"], "watchlist: inside a top-level list")
    eq(PlexParser.watchlist(#"{"MediaContainer":{"Metadata":[{"ratingKey":"k","type":"movie","title":"A","year":"x"}]}}"#).first?.year, nil,
       "watchlist: a year that is not a number")

    // MARK: Seerr answers
    check(SeerrParser.page(#"{"page":1}"#) == nil, "seerr page: no results")
    check(SeerrParser.page("garbage") == nil, "seerr page: not JSON")
    let bare = SeerrParser.page(#"{"results":[]}"#)
    eq(bare?.page, 1, "seerr page: page defaults to 1")
    eq(bare?.totalPages, 1, "seerr page: total defaults to 1")
    let oddSeerr = SeerrParser.page(#"{"page":"2","totalPages":"9","results":["x",null,{"id":"7","mediaType":"movie","title":"T","releaseDate":"20x1-01-01","voteAverage":-1},{"id":8,"mediaType":"tv","title":"Has no name"},{"id":9,"mediaType":"tv","name":"S","firstAirDate":"1999"}]}"#)
    eq(oddSeerr?.page, 2, "seerr page: page as text")
    eq(oddSeerr?.totalPages, 9, "seerr page: total as text")
    eq(oddSeerr?.items.map(\.tmdbId), [7, 9], "seerr page: a show needs a name")
    eq(oddSeerr?.items.first?.year, nil, "seerr page: a date that is not a year")
    eq(oddSeerr?.items.first?.rating, nil, "seerr page: a negative vote")
    eq(oddSeerr?.items.last?.year, 1999, "seerr page: a bare year")
    eq(oddSeerr?.items.last?.id, "tv:9", "a show's request key")
    eq(oddSeerr?.items.first?.id, "movie:7", "a movie's request key")

    check(SeerrParser.detail("garbage", isMovie: true) == nil, "detail: not JSON")
    check(SeerrParser.detail(#"{"id":1,"name":"Show"}"#, isMovie: true) == nil, "detail: a movie needs a title")
    let plain = SeerrParser.detail(#"{"id":1,"name":"Show","seasons":"none","mediaInfo":{"seasons":[{"status":5}],"requests":[{"seasons":[{"x":1}]}]}}"#, isMovie: false)
    eq(plain?.seasons.count, 0, "detail: seasons of the wrong type")
    let downloads = SeerrParser.detail(#"{"id":1,"title":"M","mediaInfo":{"status":3,"downloadStatus":[{"size":"100","sizeLeft":"25","estimatedCompletionTime":"2030-01-01T00:00:00.500Z"},{"size":0}]}}"#,
                                       isMovie: true, now: Date(timeIntervalSince1970: 0))
    eq(downloads?.title.download?.percent, 75, "detail: sizes as text")
    eq(downloads?.title.download?.finishesAt, nil, "detail: a file with no time means no finish time")
    let fixedNow = Date(timeIntervalSince1970: 1_000_000)
    let soon = SeerrParser.detail(#"{"id":1,"title":"M","mediaInfo":{"downloadStatus":[{"size":10,"sizeLeft":5,"estimatedCompletionTime":"not a date","timeLeft":"00:01:00"},{"size":10,"sizeLeft":0,"timeLeft":"00:00:30"}]}}"#,
                                  isMovie: true, now: fixedNow)
    eq(soon?.title.download?.finishesAt, fixedNow.addingTimeInterval(60), "detail: the last file to finish decides")
    eq(soon?.title.download?.leftBytes, 5, "detail: bytes left over all files")
    check(SeerrParser.detail(#"{"id":1,"title":"M","mediaInfo":{"downloadStatus":[{"size":0,"sizeLeft":0}]}}"#, isMovie: true)?.title.download == nil,
          "detail: nothing to download")

    check(SeerrParser.keywordId("garbage", name: "x") == nil, "keyword: not JSON")
    check(SeerrParser.keywordId(#"{"results":"x"}"#, name: "x") == nil, "keyword: results of the wrong type")
    check(SeerrParser.keywordId(#"{"results":[{"id":1,"name":2}]}"#, name: "2") == nil, "keyword: a name that is a number")
    eq(SeerrParser.userId(#"{"id":"12"}"#), 12, "user id as text")
    check(SeerrParser.userId(#"{"email":"x"}"#) == nil, "no user id")
    check(SeerrParser.userId("[]") == nil, "user id: wrong shape")

    check(SeerrParser.requests(#"{"pageInfo":{}}"#) == nil, "requests: no results")
    check(SeerrParser.requests("garbage") == nil, "requests: not JSON")
    let oddReqs = SeerrParser.requests(#"{"results":[{"type":"movie","status":"2","media":{"tmdbId":"5","status":"5"}},{"type":"movie","status":2,"media":"x"},{"type":"tv","status":2,"media":{"tmdbId":6},"seasons":[]},{"type":"tv","status":2,"media":{"tmdbId":7},"seasons":[{"status":5},{}]}]}"#)
    eq(oddReqs?.map(\.tmdbId), [5, 6, 7], "requests: ids as text, a media of the wrong type skipped")
    eq(oddReqs?.first?.media, .available, "requests: media status as text")
    eq(oddReqs?.map(\.seasonsDone), [false, false, false], "requests: no seasons, or one without a status, is not done")
    eq(SeerrRequestItem(tmdbId: 1, isMovie: true, status: 2, media: .pending, download: nil).seasonsDone, false, "a request is not done by default")

    eq(SeerrStatus.of(nil), .unknown, "no status")
    eq(SeerrStatus.of(5), .available, "status 5")
    eq(SeerrStatus.of(7), .deleted, "status 7")
    eq(SeerrStatus.of(0), .unknown, "status 0")
    eq(SeerrDownload(sizeBytes: 0, leftBytes: 0).percent, 0, "no size, no percent")
    eq(SeerrDownload(sizeBytes: 100, leftBytes: 150).percent, 0, "more left than the size")
    eq(SeerrDownload(sizeBytes: 100, leftBytes: -50).percent, 100, "less than nothing left")
    eq(SeerrSeason(number: 1, available: false, requested: false).requestable, true, "a season nobody asked for")
    eq(SeerrSeason(number: 1, available: true, requested: false).requestable, false, "a season that is there")
    eq(requestKey(tmdbId: 5, isMovie: false), "tv:5", "show request key")
    check(DayStamp("2026-13-01") == nil && DayStamp("2026-12-32") == nil && DayStamp("2026-1-01") == nil && DayStamp(nil) == nil
          && DayStamp("abcd-ef-gh") == nil && DayStamp("2026/12/01") == nil, "day stamps that are not days")
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    eq(DayStamp(Date(timeIntervalSince1970: 86_400 * 365), calendar: utc), DayStamp(year: 1971, month: 1, day: 1), "a day from a date")
    check(DayStamp(year: 2026, month: 1, day: 31) < DayStamp(year: 2026, month: 2, day: 1), "days order")
    eq(DayStamp(year: 2026, month: 3, day: 1).days(to: DayStamp(year: 2026, month: 2, day: 28)), -1, "a day back")
    eq(DayStamp(year: 1, month: 1, day: 1).days(to: DayStamp(year: 2, month: 1, day: 1)), 365, "days in year 1")
    eq(DayStamp(year: -1, month: 3, day: 1).days(to: DayStamp(year: 0, month: 3, day: 1)), 366, "days across year 0, a leap year")

    // Model ids and raw values the app stores.
    eq(ServerLibraryType(rawValue: "show"), .show, "library type from text")
    eq(ServerItemType(rawValue: "episode"), .episode, "item type from text")
    check(ServerItemType(rawValue: "season") == nil, "no season items")
    eq(ServerRoute.relay.rawValue, 2, "relay is the worst route")
    let item = ServerItem(ratingKey: "k", type: .movie, title: "T", year: nil, thumb: nil, summary: nil, partKey: nil, season: nil, episode: nil)
    eq(item.id, "k", "an item's id is its key")
    eq(item.viewOffsetMs + item.durationMs + item.lastViewedAt + item.addedAt, 0, "an item's times default to nothing")
    eq(SeerrTitle(tmdbId: 3, isMovie: true, title: "T", year: nil, posterPath: nil, overview: nil, status: .unknown, download: nil).rating, nil,
       "a title has no rating by default")
}

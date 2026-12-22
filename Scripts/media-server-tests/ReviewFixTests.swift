// The fixes from the media server review (Android docs/MediaServers.md section 3a and its twins):
// changes made here that must win the merge, sign-ins that cannot be read, requests, 4K, address
// rules, a server that is off, and library pages that shift while they are read.

import Foundation

func reviewFixTests() async {
    stampTests()
    requestFixTests()
    fourKTests()
    localHostTests()
    awayTests()
    await seerrUnansweredTests()
    await connectGraceTests()
    await shiftedPageTests()
    await serverListTests()
    await protectionPageTests()
    addressCopyTests()
    await unsentOnceTests()
}

private func stampTests() {
    // A change made here in the same second as the last one, or behind a device whose clock runs
    // ahead, still wins the merge.
    let stored: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 100)]
    let same = SharedSetup.after(stored, part: "seerr", value: SharedSetup.seerrEntry(url: "https://b.example.test", changedAt: 100))
    eq(SharedSetup.changedAt(same), 101, "a change in the same second is stamped after the last")
    let ahead: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 500)]
    let behind = SharedSetup.after(ahead, part: "seerr", value: SharedSetup.seerrEntry(url: "https://b.example.test", changedAt: 100))
    eq(SharedSetup.changedAt(behind), 501, "behind a clock that runs ahead")
    eq(SharedSetup.seerrURL(SharedSetup.merge(ahead, ["seerr": behind])), "https://b.example.test", "and so wins the merge")
    let later = SharedSetup.seerrEntry(url: "https://b.example.test", changedAt: 900)
    eq(SharedSetup.changedAt(SharedSetup.after(ahead, part: "seerr", value: later)), 900, "a later change keeps its time")
    eq(SharedSetup.changedAt(SharedSetup.after(stored, part: "seerr", value: SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 100))),
       100, "the same part again is not moved")
    eq(SharedSetup.changedAt(SharedSetup.after([:], part: "seerr", value: later)), 900, "nothing stored")
    eq(SharedSetup.stamp(after: 5, now: 10), 10, "a stamp is now")
    eq(SharedSetup.stamp(after: 10, now: 10), 10, "now, also in the same second")
    eq(SharedSetup.stamp(after: 12, now: 10), 13, "after a stamp from a clock ahead")

    // Through the store: recording twice in the same second keeps the second.
    let suite = "aerio.media-review-tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    MediaSharedStore.record(part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 100), defaults)
    MediaSharedStore.record(part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: "https://b.example.test", changedAt: 100), defaults)
    eq(SharedSetup.seerrURL(MediaSharedStore.stored(defaults)), "https://b.example.test", "recorded twice in a second: the second stays")
    let other: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 100)]
    eq(SharedSetup.seerrURL(SharedSetup.merge(other, MediaSharedStore.stored(defaults))), "https://b.example.test",
       "and beats the first one's copy on another device")
    defaults.removePersistentDomain(forName: suite)

    // A sign-in whose Keychain is locked is not a sign-out.
    check(SharedSetup.signOutPart(at: 50, signedIn: true) == nil, "signed in but unreadable: nothing is sent")
    check(SharedSetup.signOutPart(at: 50, signedIn: false).map(SharedSetup.isSignOut) == true, "signed out: a sign-out is sent")
    check(SharedSetup.signOutPart(at: 0, signedIn: false) == nil, "never signed in: nothing")
}

private func req(_ id: Int, _ s: RequestState) -> OpenRequest {
    OpenRequest(title: RequestedTitle(tmdbId: id, isMovie: true, title: "T\(id)"), state: s)
}

private func requestFixTests() {
    // A request waited for whose name could not be read this time is still waited for, so its
    // arrival is announced later.
    let board = ReadyBoard(waiting: ["movie:1", "movie:2"])
    let held = RequestRules.update(board: board, requests: [req(2, .searching)], playedAtMs: [:], nowMs: 1, unread: ["movie:1"])
    eq(held.board.waiting, ["movie:1", "movie:2"], "an unread request stays waited for")
    eq(RequestRules.update(board: held.board, requests: [req(1, .ready)], playedAtMs: [:], nowMs: 2).newlyReady.map(\.tmdbId), [1],
       "and is announced when it arrives")
    let dropped = RequestRules.update(board: board, requests: [req(2, .searching)], playedAtMs: [:], nowMs: 1)
    check(!dropped.board.waiting.contains("movie:1"), "a request no longer listed is no longer waited for")
    check(!RequestRules.update(board: board, requests: [], playedAtMs: [:], nowMs: 1, unread: ["movie:3"]).board.waiting.contains("movie:3"),
          "an unread request never waited for is not waited for")

    // Ready to Watch lists the arrived titles; My Requests the open ones.
    var arrived = ReadyBoard(ready: [RequestedTitle(tmdbId: 7, isMovie: true, title: "Here")])
    let shown = RequestRules.shown([req(3, .searching), req(4, .ready)], board: arrived)
    eq(shown.map(\.title.tmdbId), [3, 7], "open requests, then what arrived")
    eq(shown.last?.state, .ready, "an arrived title is ready")
    arrived = RequestRules.dismiss(arrived, key: "movie:7")
    eq(RequestRules.shown([], board: arrived), [], "a dismissed title is not shown")
    eq(SeerrClient.requestCount, 100, "enough requests read that an older one waited for is not lost")
}

private func fourKTests() {
    let body = """
    {"results":[
     {"type":"movie","status":2,"is4k":true,"media":{"tmdbId":1,"status":2,"status4k":5,
      "downloadStatus":[{"size":100,"sizeLeft":50}],"downloadStatus4k":[]}},
     {"type":"movie","status":2,"is4k":false,"media":{"tmdbId":2,"status":3,"status4k":5,
      "downloadStatus":[{"size":100,"sizeLeft":25}],"downloadStatus4k":[{"size":100,"sizeLeft":90}]}},
     {"type":"movie","status":2,"media":{"tmdbId":3,"status":5}}
    ]}
    """
    let items = SeerrParser.requests(body) ?? []
    eq(items.map(\.tmdbId), [1, 2, 3], "requests read")
    eq(items[0].media, .available, "a 4K request follows the 4K copy's status")
    check(items[0].download == nil, "and the 4K copy's download")
    eq(items[1].media, .processing, "the usual request follows the usual copy")
    eq(items[1].download?.percent, 75, "and its download")
    eq(items[2].media, .available, "a request that does not say is the usual one")

    let show = """
    {"id":9,"name":"Show","seasons":[{"seasonNumber":1},{"seasonNumber":2},{"seasonNumber":3}],
     "mediaInfo":{"status":3,"seasons":[{"seasonNumber":1,"status":5}],
      "requests":[{"status":2,"is4k":true,"seasons":[{"seasonNumber":2}]},{"status":2,"seasons":[{"seasonNumber":3}]}]}}
    """
    let seasons = SeerrParser.detail(show, isMovie: false)?.seasons ?? []
    eq(seasons.map(\.requested), [false, false, true], "a 4K request leaves the usual season open to ask for")
}

private func localHostTests() {
    for home in ["localhost", "nas.local", "nas.lan", "nas.home", "box.home.arpa", "media.internal", "nas.localdomain", "nas",
                 "10.0.0.2", "172.16.0.1", "192.168.1.5", "127.0.0.1", "169.254.1.1", "100.64.0.1",
                 "::1", "[::1]", "fd00::1", "[fe80::1%en0]", "FD12::1"] {
        check(LocalHost.isLocal(home), "\(home) is at home")
    }
    for away in ["example.com", "my.nas", "8.8.8.8", "172.32.0.1", "100.128.0.1", "256.1.1.1", "2001:db8::1", "[2001:db8::1]", "::2", "10.0.0"] {
        check(!LocalHost.isLocal(away), "\(away) is away")
    }
    eq(SeerrAddress.parse("http://[2001:db8::1]:5055"), .needsHTTPS, "a public IPv6 address needs https")
    eq(SeerrAddress.parse("http://nas.lan:5055"), .ok("http://nas.lan:5055"), "a home name of the router's")
    eq(SeerrAddress.parse("http://169.254.3.4:5055"), .ok("http://169.254.3.4:5055"), "link-local")
    eq(ServerPlayback.route("http://nas.lan:8096"), .local, "a .lan name plays as at home")
    eq(ServerPlayback.route("http://nas:8096"), .local, "a one-word name plays as at home")
    // A bare internet address is never sent a password over plain http.
    eq(ServerAddress.normalize("emby.example.com", root: EmbyClient.root), "https://emby.example.com", "a bare internet name is https")
    eq(ServerAddress.normalize("8.8.8.8:8920", root: EmbyClient.root), "https://8.8.8.8:8920", "a bare public address keeps its port")
    eq(ServerAddress.normalize("http://emby.example.com", root: EmbyClient.root), "http://emby.example.com", "typed http stays")
    eq(ServerAddress.normalize("nas.lan", root: EmbyClient.root), "http://nas.lan:8096", "a home name is http on the usual port")
}

private func awayTests() {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var memory = AwayMemory()
    check(!memory.isAway("emby|http://nas:8096", now: t0), "nothing remembered")
    memory.away("emby|http://nas:8096", now: t0)
    check(memory.isAway("emby|http://nas:8096", now: t0.addingTimeInterval(19)), "left alone for a while")
    check(!memory.isAway("emby|http://nas:8096", now: t0.addingTimeInterval(AwayMemory.retrySeconds)), "asked again after it")
    check(!memory.isAway("emby|http://other:8096", now: t0.addingTimeInterval(1)), "another address is asked at once")
    check(!memory.isAway("emby|http://nas:8096", now: t0.addingTimeInterval(-5)), "a clock set back asks again")
    memory.back()
    check(!memory.isAway("emby|http://nas:8096", now: t0.addingTimeInterval(1)), "Reconnect asks at once")
}

private func seerrUnansweredTests() async {
    let silent = SeerrConnector(transport: FakeTransport { _ in nil }, plexToken: "plex-token", userNames: [:])
    check(await silent.connect(.plex, urls: ["https://seerr.test"]).unanswered, "no answer: tried again later")
    let refusing = SeerrConnector(transport: FakeTransport { _ in res(403) }, plexToken: "plex-token", userNames: [:])
    check(!(await refusing.connect(.plex, urls: ["https://seerr.test"]).unanswered), "a refusal is an answer")
    let noPlex = SeerrConnector(transport: FakeTransport { _ in nil }, plexToken: nil, userNames: [:])
    check(!(await noPlex.connect(.plex, urls: ["https://seerr.test"]).unanswered), "nothing to sign in with is not a silent server")
    check(!SeerrConnector.Outcome.connected(session: "s", with: .plex).unanswered, "connected")
}

private func connectGraceTests() async {
    // A home address that never answers does not hold up one that did for its whole timeout.
    let home = PlexConnection(uri: "https://home.test:32400", local: true, relay: false)
    let away = PlexConnection(uri: "https://away.test:32400", local: false, relay: false)
    let root = fixtureText("plex-server-root.json")
    let hanging = FakeTransport { req in
        if req.url.hasPrefix(home.uri) { try? await Task.sleep(nanoseconds: 5_000_000_000); return nil }
        return res200(root)
    }
    let started = Date()
    let link = await PlexClient(transport: hanging, clientId: "c")
        .connect(PlexServer(id: "s", name: "S", owned: true, accessToken: "t", connections: [home, away]))
    let took = Date().timeIntervalSince(started)
    eq(link?.connection, away, "the address that answered is used")
    check(took >= Double(PlexClient.connectGrace) / 1e9 * 0.9 && took < 3, "after a short wait for the better one (\(took) s)")
}

/// A server whose library gains a title while it is read page by page.
private final class Shifting: @unchecked Sendable { var server: FakeServer? }

private func shiftedPageTests() async {
    let movies = (0..<250).map { aMovie(String(format: "m%03d", $0)) }
    let box = Shifting()
    let server = FakeServer(.emby, id: "emby-a", movies: movies, delay: { call in
        // Just before the second page: a new title at the front moves the last of the first page onto it.
        if call == "page m \(ServerLibraryReader.pageSize)" { box.server?.setMovies([aMovie("new")] + movies) }
    })
    box.server = server
    let rows = await ServerLibraryReader.read(TaggedSession(server))
    let keys = rows?.movies.map(\.ratingKey) ?? []
    eq(keys.count, Set(keys).count, "a title the pages shifted onto twice is listed once")
    eq(keys.count, 250, "every title read")
}

private func serverListTests() async {
    // A token plex.tv refuses is an answer; only no answer is worth asking again on every pull.
    func list(_ reply: @escaping @Sendable (MediaHTTPRequest) async -> MediaHTTPResponse?) async -> PlexServerList {
        await PlexClient(transport: FakeTransport(reply), clientId: "c").serverList(token: "t")
    }
    eq(await list { _ in res(401) }, .refused, "a revoked token is refused")
    eq(await list { _ in res(403) }, .refused, "and so is a forbidden one")
    eq(await list { _ in nil }, .unanswered, "no answer")
    eq(await list { _ in res(500) }, .unanswered, "a broken plex.tv is no answer")
    eq(await list { _ in res200(#"{"not":"a list"}"#) }, .unanswered, "nor is a body of the wrong shape")
    guard case .servers(let found) = await list({ _ in res200(fixtureText("plex-resources.json")) }) else {
        return check(false, "the servers are read")
    }
    check(!found.isEmpty, "the servers are read")
    let same = await PlexClient(transport: FakeTransport { _ in res(401) }, clientId: "c").servers(token: "t")
    check(same == nil, "servers(token:) still says nil for both")
}

private func protectionPageTests() async {
    let page = "<!DOCTYPE html><html><title>Just a moment...</title></html>"
    func client(me: MediaHTTPResponse, post: MediaHTTPResponse = res(403)) -> SeerrClient {
        SeerrClient(transport: FakeTransport { req in pathOf(req.url).hasSuffix("/auth/me") ? me : post }, baseURL: "https://seerr.test")
    }
    check(!(await client(me: res(403, page)).signedOut(session: "s")), "a protection page is not a sign-out")
    check(!(await client(me: res(403, "error code: 1010")).signedOut(session: "s")), "nor its short form")
    check(await client(me: res(403, #"{"message":"Unauthorized"}"#)).signedOut(session: "s"), "the server's own 403 is")
    eq(await client(me: res(403, page)).request(tmdbId: 1, isMovie: true, seasons: nil, session: "s"), .notAllowed,
       "a request behind a protection page keeps its session")
    check(SeerrClient.isProtectionPage("  <html>") && !SeerrClient.isProtectionPage("{}"), "what a protection page looks like")
}

private func addressCopyTests() {
    let away = ServerSignInCopy.noServer(.emby, typed: "emby.example.com")
    check(away.contains("http://"), "a bare internet address that failed over https says to type http://")
    for typed in ["http://emby.example.com", "https://emby.example.com", "nas.lan", "192.168.1.20", ""] {
        eq(ServerSignInCopy.noServer(.emby, typed: typed), ServerSignInCopy.noServer(.emby), "the usual words for \(typed)")
    }
}

@MainActor private func unsentOnceTests() async {
    // Two refreshes at once send a change the server did not take once, not twice.
    let server = FakeServer(.emby, id: "emby-a", delay: { call in
        if call.hasPrefix("favorite ") { try? await Task.sleep(nanoseconds: 50_000_000) }
    })
    let list = ServerWatchlist(ServerWatchlist.Host(
        tags: { ["emby-a"] }, session: { _ in TaggedSession(server) },
        now: { Date(timeIntervalSince1970: 1_000_000) }, changed: { _ in }))
    server.setSilent(true)
    await list.set(["emby-a:1"], on: true)
    server.setSilent(false)
    server.clearCalls()
    let one = Task { await list.refresh() }
    let two = Task { await list.refresh() }
    await one.value
    await two.value
    eq(server.calls.filter { $0.hasPrefix("favorite ") }, ["favorite 1 true"], "sent once")
}

// Signing in to Emby step by step, Emby's favorites as a watchlist, the request server with an Emby
// account, and the words that change with the servers set up.

import Foundation

@MainActor func embySignInTests() async {
    await embyAddressSignInTests()
    await embyCodeSignInTests()
    await serverWatchlistTests()
    await seerrWithEmbyTests()
    serverWordsTests()
    embyConfigTests()
    continueCopiesTests()
}

/// Lets a made-up network leave the sign-in while it is being asked something.
@MainActor private final class Door {
    var leaving: () -> Void = {}
    func leave() { leaving() }
}

/// A sign-in under test, and what it handed over.
@MainActor private final class SignInProbe {
    let net: FakeTransport
    private(set) var kept: [(UserServer, UserSignIn)] = []
    private(set) var model: EmbySignInModel!

    init(_ net: FakeTransport, pause: @escaping @Sendable () async -> Void = {}) {
        self.net = net
        model = EmbySignInModel(EmbySignInModel.Host(
            client: { EmbyClient(transport: net, deviceId: "d", version: "1") },
            connect: { EmbyConnect(transport: net, deviceId: "d", version: "1") },
            signedIn: { [weak self] in self?.kept.append(($0, $1)) },
            pause: pause))
    }

    /// Does something and waits for what it started.
    func after(_ act: (EmbySignInModel) -> Void) async {
        act(model)
        await model.job?.value
    }
}

@MainActor private func embyAddressSignInTests() async {
    let p = SignInProbe(embyServer())
    let m = p.model!
    check(m.step == .idle && !m.busy && m.error == nil && p.net.requests.isEmpty, "nothing is asked before someone signs in")
    m.start()
    eq(m.step, .choosing, "first, how")
    m.typeAddress()
    eq(m.step, .address, "then an address")
    m.submitAddress("192.168.1.20")
    check(m.busy, "busy while it is asked")
    await m.job?.value
    guard case .users(let server, let users) = m.step else { return check(false, "the server's users are offered, not \(m.step)") }
    check(server.name == "Home Emby" && users.map(\.name) == ["alex", "kids"] && !m.busy, "the server's users")
    m.pick(server, users[0])
    eq(m.step, .password(server, userName: "alex"), "a user with a password is asked for it")
    await p.after { $0.signIn(server, userName: " alex ", password: "wrong") }
    check(m.error == ServerSignInCopy.refused(.emby) && p.kept.isEmpty && !m.busy, "a wrong password")
    eq(m.step, .password(server, userName: "alex"), "can be typed again")
    await p.after { $0.signIn(server, userName: "  ", password: "x") }
    eq(m.error, ServerSignInCopy.enterName, "a name is needed")
    await p.after { $0.signIn(server, userName: " alex ", password: "right") }
    check(p.kept.count == 1 && p.kept[0].0 == server && p.kept[0].1.token == "token-secret", "signed in once")
    check(m.step == .idle && m.error == nil && !m.busy, "and done")
    eq(bodyObject(p.net.last)?["Username"] as? String, "alex", "the name is trimmed")

    let sent = p.net.requests.count
    await p.after { $0.pick(server, users[1]) }
    eq(p.net.requests.count, sent + 1, "a user with no password signs in at once")
    eq(bodyObject(p.net.last)?["Pw"] as? String, "", "with an empty one")
    m.anotherUser(server)
    eq(m.step, .password(server, userName: nil), "or a name can be typed")
    m.cancel()
    eq(m.step, .idle, "cancel leaves")

    let silent = SignInProbe(FakeTransport { _ in nil })
    silent.model.typeAddress()
    await silent.after { $0.submitAddress("192.168.1.20") }
    check(silent.model.error == ServerSignInCopy.noServer(.emby) && silent.model.step == .address, "no server there")

    let hidden = SignInProbe(embyServer { pathOf($0.url).hasSuffix("/Users/Public") ? res200("[]") : nil })
    await hidden.after { $0.submitAddress("192.168.1.20") }
    eq(hidden.model.step, .password(server, userName: nil), "a hidden user list still lets a name be typed")

    // Leaving while the server answers: the late answer changes nothing.
    let left = SignInProbe(embyServer())
    left.model.submitAddress("192.168.1.20")
    let late = left.model.job
    left.model.cancel()
    await late?.value
    check(left.model.step == .idle && !left.model.busy && left.model.error == nil, "a late answer after leaving is dropped")
    left.model.signIn(server, userName: "alex", password: "right")
    let lateSignIn = left.model.job
    left.model.cancel()
    await lateSignIn?.value
    check(left.kept.isEmpty, "nor does a sign-in left behind finish")
}

@MainActor private func embyCodeSignInTests() async {
    /// Connect as the fixtures have it, on top of the server itself.
    func network(servers: String? = nil, polls: [String?] = ["connect-pin-confirmed"], refuse: String = "none") -> FakeTransport {
        let asked = Counter()
        return embyServer { req in
            let path = pathOf(req.url)
            if path.hasSuffix(refuse) { return res(500) }
            switch (req.method, path) {
            case ("POST", "/service/pin"): return res200(fixtureText("emby/connect-pin-created.json"))
            case ("GET", "/service/pin"):
                asked.bump()
                return polls[min(asked.value, polls.count) - 1].map { res200(fixtureText("emby/\($0).json")) } ?? res(500)
            case ("POST", "/service/pin/authenticate"): return res200(fixtureText("emby/connect-pin-authenticate.json"))
            case ("GET", "/service/servers"): return res200(servers ?? fixtureText("emby/connect-servers.json"))
            default: return nil
            }
        }
    }
    let pauses = Counter()
    let p = SignInProbe(network(polls: ["connect-pin-waiting", nil, "connect-pin-confirmed"]), pause: { pauses.bump() })
    await p.after { $0.startConnect() }
    eq(pauses.value, 3, "a pause before every question, also after one that got no answer")
    guard case .connectServers(let servers) = p.model.step else { return check(false, "the account's servers are offered, not \(p.model.step)") }
    eq(servers.map(\.name), ["Home Emby", "Cabin"], "the account's servers")
    await p.after { $0.pickConnectServer(servers[0]) }
    check(p.kept.count == 1 && p.kept[0].1.token == "server-token-secret" && p.model.step == .idle, "joined with the server's own token")
    await p.after { $0.pickConnectServer(servers[0]) }
    eq(p.model.error, EmbyCopy.startAgain, "the account is not kept after that")

    let first = fixtureText("emby/connect-servers.json")
    let list = (try? JSONSerialization.jsonObject(with: Data(first.utf8))) as? [Any] ?? []
    let one = String(decoding: (try? JSONSerialization.data(withJSONObject: Array(list.prefix(1)))) ?? Data(), as: UTF8.self)
    let single = SignInProbe(network(servers: one))
    await single.after { $0.startConnect() }
    check(single.kept.count == 1 && single.model.step == .idle, "an account's only server is joined at once")
    let unreachable = SignInProbe(network(servers: one, refuse: "/Connect/Exchange"))
    await unreachable.after { $0.startConnect() }
    eq(unreachable.model.error, "Could not reach Home Emby. Check that it is on, then try again.", "unless it does not answer")

    for (net, message, what) in [
        (network(refuse: "/service/pin"), EmbyCopy.noConnect, "no code"),
        (network(polls: ["connect-pin-expired"]), EmbyCopy.expired, "an expired code"),
        (network(refuse: "/service/pin/authenticate"), EmbyCopy.connectUnfinished, "no account"),
        (network(refuse: "/service/servers"), EmbyCopy.noServerList, "no list of servers"),
        (network(servers: "[]"), EmbyCopy.noServers, "an account with no server"),
    ] {
        let failing = SignInProbe(net)
        await failing.after { $0.startConnect() }
        check(failing.model.error == message && failing.kept.isEmpty && !failing.model.busy, "Emby Connect: \(what)")
    }

    // Leaving while any one question is out: its late answer signs nobody in and asks nothing more.
    for (method, path) in [("POST", "/service/pin"), ("GET", "/service/pin"), ("POST", "/service/pin/authenticate"), ("GET", "/service/servers"),
                           ("GET", "/System/Info/Public"), ("GET", "/Connect/Exchange")] {
        let door = Door()
        let inner = network(servers: one)
        let net = FakeTransport { req in
            if req.method == method && pathOf(req.url).hasSuffix(path) { await door.leave() }
            return await inner.reply(req)
        }
        let leaving = SignInProbe(net)
        door.leaving = { leaving.model.cancel() }
        await leaving.after { $0.startConnect() }
        check(leaving.kept.isEmpty && leaving.model.step == .idle && leaving.model.error == nil && !leaving.model.busy, "left during \(method) \(path)")
        check(net.last.map { $0.method == method && pathOf($0.url).hasSuffix(path) } == true, "nothing is asked after \(method) \(path)")
    }

    // Leaving while the code waits stops the asking.
    let waiting = SignInProbe(network(polls: ["connect-pin-waiting"]), pause: { try? await Task.sleep(nanoseconds: 2_000_000) })
    waiting.model.startConnect()
    let job = waiting.model.job
    for _ in 0..<2_000 where waiting.model.step == .idle { try? await Task.sleep(nanoseconds: 1_000_000) }
    eq(waiting.model.step, .code("48213"), "the code to enter")
    waiting.model.cancel()
    await job?.value
    let asked = waiting.net.requests.count
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(waiting.net.requests.count == asked && waiting.model.step == .idle, "no more questions after leaving")
}

/// The app around the watchlist.
@MainActor private final class WatchlistProbe {
    var servers: [String: FakeServer]
    var clock = Date(timeIntervalSince1970: 1_000_000)
    private(set) var told: [[String]] = []
    private(set) var list: ServerWatchlist!

    init(_ servers: [String: FakeServer]) {
        self.servers = servers
        list = ServerWatchlist(ServerWatchlist.Host(
            tags: { [unowned self] in Array(self.servers.keys) },
            session: { [unowned self] tag in self.servers[tag].map { TaggedSession($0) } },
            now: { [unowned self] in self.clock },
            changed: { [unowned self] items in self.told.append(items.map(\.discoverKey)) }))
    }
}

@MainActor private func serverWatchlistTests() async {
    let plexOnly = WatchlistProbe(["plex": FakeServer()])
    await plexOnly.list.refresh()
    await plexOnly.list.set(["1"], on: true)
    check(plexOnly.servers["plex"]!.calls.isEmpty && plexOnly.told.isEmpty && plexOnly.list.known, "a Plex home asks nothing here")

    let a = FakeServer(.emby, id: "emby-a", favorites: [aMovie("1", tmdb: "11", year: 2016), aShow("2", tmdb: "22"), anEpisode("3", of: "2", 1, 1)])
    let b = FakeServer(.emby, id: "emby-b", favorites: [aMovie("9", tmdb: "99")])
    let p = WatchlistProbe(["plex": FakeServer(), "emby-b": b, "emby-a": a])
    check(!p.list.known, "not known before it is read")
    await p.list.refresh()
    eq(p.list.items.map(\.discoverKey), ["emby-a:1", "emby-a:2", "emby-b:9"], "movies and shows of every server, in a fixed order")
    check(p.list.items[0] == PlexWatch(discoverKey: "emby-a:1", isMovie: true, title: "Movie 1", year: 2016, tmdbId: "11"), "as the Watchlist takes them")
    check(p.told.count == 1 && p.list.known && p.servers["plex"]!.calls.isEmpty, "told once, Plex not asked")
    await p.list.refresh()
    check(a.calls.count == 1 && b.calls.count == 1, "a read is good for five minutes")
    p.clock += ServerWatchlist.staleAfter
    b.setSilent(true)
    await p.list.refresh()
    check(p.list.items.count == 3 && p.told.count == 1, "a silent server keeps its titles")
    await p.list.refresh()
    eq(b.calls.count, 3, "and is asked again next time")

    b.setSilent(false)
    a.clearCalls()
    b.clearCalls()
    await p.list.set(["emby-a:1", "77"], on: false)
    check(a.calls.count == 1 && b.calls.isEmpty, "only the title's server is told, and never Plex")
    eq(p.list.items.map(\.discoverKey), ["emby-a:2", "emby-b:9"], "a title taken off goes at once")
    a.setSilent(true)
    await p.list.set(["emby-a:2"], on: false)
    eq(p.list.items.map(\.discoverKey), ["emby-b:9"], "also when the server did not take it")
    await p.list.refresh()
    eq(p.list.items.map(\.discoverKey), ["emby-b:9"], "and it does not come back before the server is told")
    a.setSilent(false)
    a.clearCalls()
    await p.list.refresh()
    eq(a.calls.first, "favorite 2 false", "the change is sent again before the next read")
    a.clearCalls()
    p.clock += ServerWatchlist.staleAfter
    await p.list.refresh()
    check(!a.calls.contains { $0.hasPrefix("favorite ") }, "and once taken, not again")
    // A title the server never takes is given up after a few tries.
    a.setSilent(true)
    await p.list.set(["emby-a:1"], on: true)
    for _ in 0..<ServerWatchlist.maxTries { await p.list.refresh() }
    a.setSilent(false)
    a.clearCalls()
    p.clock += ServerWatchlist.staleAfter
    await p.list.refresh()
    check(!a.calls.contains { $0.hasPrefix("favorite ") }, "given up after \(ServerWatchlist.maxTries) tries")
    p.list.reset()
    check(p.list.items.isEmpty && p.told.last == [] && !p.list.known, "another account starts empty")

    // An answer to the last account's question is dropped.
    let gate = Counter()
    let slow = FakeServer(.emby, id: "emby-a", favorites: [aMovie("1")], delay: { _ in
        gate.bump()
        try? await Task.sleep(nanoseconds: 30_000_000)
    })
    let q = WatchlistProbe(["emby-a": slow])
    let reading = Task { await q.list.refresh() }
    for _ in 0..<2_000 where gate.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    q.list.reset()
    await reading.value
    check(q.list.items.isEmpty && q.told.isEmpty, "a late answer for another account is dropped")
}

private func seerrWithEmbyTests() async {
    let ok = FakeTransport { req in
        pathOf(req.url).hasSuffix("/auth/jellyfin") ? MediaHTTPResponse(status: 200, body: "{}", setCookie: "connect.sid=abc; Path=/") : res200(fixtureText("settings-public-emby.json"))
    }
    let client = SeerrClient(transport: ok, baseURL: "http://192.168.1.5:5055")
    eq(await client.signIn(user: "alex", password: "pw-secret"), .ok(session: "connect.sid=abc"), "signed in with Emby")
    eq(ok.last?.url, "http://192.168.1.5:5055/api/v1/auth/jellyfin", "where Seerr takes Emby accounts")
    eq(bodyObject(ok.last) as? [String: String], ["username": "alex", "password": "pw-secret"], "in the body alone")
    eq(await client.mediaServerType(), 3, "a server set up for Emby")
    eq(ok.last?.headers["Cookie"], nil, "asked without a session")
    let overseerr = FakeTransport { _ in res200(fixtureText("settings-public-overseerr.json")) }
    check(await SeerrClient(transport: overseerr, baseURL: "http://a").mediaServerType() == nil, "Overseerr does not say")
    let refusing = FakeTransport { _ in res(403, #"{"message":"x"}"#) }
    eq(await SeerrClient(transport: refusing, baseURL: "http://a").signIn(user: "a", password: "b"), .refused, "a refusal")
    check(await SeerrClient(transport: refusing, baseURL: "http://a").mediaServerType() == nil, "no answer to go by")
}

private func serverWordsTests() {
    defer { ServerNaming.setUp([.plex], requests: nil) }
    ServerNaming.setUp([.plex], requests: .plex)
    eq([SourceBadge.plex, SourceBadge.partPlex, SourceBadge.both, DetailCopy.getOnServer, MediaServerCopy.search(movies: true), MediaServerCopy.search(movies: false)],
       ["On Plex", "Partly on Plex", "Plex + Playlist", "Get on Plex", "Search Plex Movies", "Search Plex Shows"], "Plex alone reads as it always has")
    eq(MediaServerCopy.nothingHere, "Nothing from Plex is shown here. Check which libraries are chosen in Settings, Media Server.", "and so does an empty library")
    eq(SourceBadge.card(onServer: true, standIn: true, others: false), "Plex + Playlist", "a stand-in's badge with Plex alone is as it was")
    ServerNaming.setUp([.emby], requests: .emby)
    eq([SourceBadge.plex, SourceBadge.both, DetailCopy.sourceBadge(onServer: false, inPlaylist: false), DetailCopy.getOnServer, MediaServerCopy.search(movies: true)],
       ["On Emby", "Emby + Playlist", "Not on Emby yet", "Get on Emby", "Search Emby Movies"], "Emby alone")
    check(DetailCopy.requestHint.hasPrefix("Your Emby server will get it."), "a request goes to Emby")
    ServerNaming.setUp([.plex, .emby], requests: nil)
    eq([SourceBadge.plex, SourceBadge.both, DetailCopy.getOnServer, MediaServerCopy.search(movies: true), MediaServerCopy.search(movies: false)],
       ["On Media Server", "Media Server + Playlist", "Request", "Search Movies", "Search TV Shows"], "several servers name none")
    eq([SourceBadge.card(onServer: true, standIn: true, others: true), SourceBadge.card(onServer: true, standIn: false, others: true),
        SourceBadge.card(onServer: false, standIn: false, others: true)],
       ["On Media Server", "Media Server + Playlist", "In Playlist"], "a card for a title only servers have does not claim a playlist copy")
    check(MediaServerCopy.nothingHere.hasPrefix("Nothing from your media servers"), "nor does an empty library")
    ServerNaming.setUp([.plex, .emby], requests: .plex)
    eq(DetailCopy.getOnServer, "Get on Plex", "a request names its server when that is known")
    check(["On Plex", "Emby + Playlist", "On Media Server"].allSatisfy(SourceBadge.namesServer) && !SourceBadge.namesServer("In Playlist"), "which badges are a server's")

    for on in [false, true] {
        let plexOnly = MediaServerCopy.ownAccounts(on: on, others: false), withEmby = MediaServerCopy.ownAccounts(on: on, others: true)
        eq(plexOnly.title, "Separate Plex account for each profile", "without Emby the setting names Plex")
        eq(plexOnly.note, on ? "Each profile signs in to Plex on its own, with its own watch history." : "All profiles use the same Plex sign-in.",
           "and so does its note")
        eq(withEmby.title, "Separate media server account for each profile", "with Emby it names media servers")
        eq(withEmby.note, on ? "Each profile signs in to your media servers on its own, with its own watch history."
                             : "All profiles use the same media server sign-ins.", "and so does its note")
    }
    eq(MediaServerCopy.subtitle([.emby, .plex, .jellyfin], seerr: true), "Plex, Emby, Jellyfin and Seerr", "settings row: all")
    eq(MediaServerCopy.subtitle([.emby], seerr: false), "Emby", "settings row: Emby")
    eq(MediaServerCopy.subtitle([.emby], seerr: true), "Emby and Seerr", "settings row: Emby and requests")
    eq(ContinueLabels.play(server: "Emby", resuming: true, named: true), "Resume from Emby", "Continue Watching names the server")
    eq(ContinueLabels.fromBeginning(server: "Emby", named: true), "Play from Beginning on Emby", "from the start too")
    eq(MediaSetupCopy.serverLine(.emby, "Home"), "Emby: Home", "set up with Emby")
    eq(MediaSetupRules.candidates(synced: nil, plexConnections: [], dispatcharrURL: nil, addresses: ["http://192.168.1.20:8096", "http://192.168.1.21:8096"]), ["http://192.168.1.20:5055", "http://192.168.1.21:5055"], "a request server beside each server")
    eq(MediaSetupRules.candidates(synced: nil, plexConnections: [], dispatcharrURL: nil, addresses: ["https://emby.example.com"]), [], "but not away from home")

    let server = UserServer(id: "s", name: "Home", address: "http://a")
    let steps: [ServerSignInModel.Step] = [.idle, .choosing, .address, .users(server, []), .password(server, userName: nil), .code("1")]
    check(Set(steps.compactMap { ServerSignInCopy.hint($0, .emby, signedIn: false) }).count == 6, "each step says what to do")
    check(ServerSignInCopy.hint(.idle, .emby, signedIn: true) == nil && ServerSignInCopy.hint(.connectServers([]), .emby, signedIn: false) == nil, "or nothing")
    check(ServerSignInCopy.user(ServerUser(id: "1", name: "a", hasPassword: true)) == "Password needed" && ServerSignInCopy.user(ServerUser(id: "1", name: "a", hasPassword: false)) == "No password", "users")
    check([ServerSignInCopy.signIn(.emby), EmbyCopy.connectSignIn, ServerSignInCopy.enterAddress].allSatisfy { !$0.isEmpty }, "buttons")

    eq(LibraryChoice.toggled("a", on: false, chosen: nil, all: ["a", "b"]), ["b"], "one library off")
    check(LibraryChoice.toggled("a", on: true, chosen: ["b"], all: ["a", "b"]) == nil, "all on is stored as all")
}

private func embyConfigTests() {
    let old = try? JSONDecoder().decode(MediaServerConfig.self, from: Data(#"{"plexServerId":"p","seerrURL":"https://r"}"#.utf8))
    check(old.map { $0[.emby] == ServerAccount() && $0[.jellyfin] == ServerAccount() && !$0.seerrVia(.emby) && $0.seerrViaPlex } == true && old?.plexServerId == "p", "a setup from before Emby reads as it was")
    var c = MediaServerConfig()
    c.plexServerId = "p"
    c.plexChangedAt = 5
    c[.emby].serverId = "e"
    c[.emby].serverName = "Home"
    check(!c[.emby].connected, "a server without a user is no sign-in")
    c[.emby].userId = "u"
    c[.emby].libraries = ["1"]
    c[.emby].changedAt = 7
    c.seerrURL = "https://r"
    c.seerrKind = "Emby"
    let back = (try? JSONEncoder().encode(c)).flatMap { try? JSONDecoder().decode(MediaServerConfig.self, from: $0) }
    check(back == c && c[.emby].connected && c.seerrVia(.emby) && !c.seerrVia(.jellyfin) && !c.seerrViaPlex, "it is stored whole")
    // Under the names an app from before Jellyfin wrote them, so its setup is found and it finds ours.
    let flat = (try? JSONEncoder().encode(c)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
    eq(Set(flat.keys.filter { $0.hasPrefix("emby") }), ["embyServerId", "embyServerName", "embyUserId", "embyLibraries", "embyChangedAt"], "Emby's stored names")
    check(!flat.keys.contains { $0.hasPrefix("jellyfin") }, "nothing of a server never signed in to")
    let before = #"{"plexServerId":"p","embyServerId":"e","embyServerName":"Home","embyUserId":"u","embyUserName":"alex","embyLibraries":["1"],"embyChangedAt":7,"notifyReady":false}"#
    let read = try? JSONDecoder().decode(MediaServerConfig.self, from: Data(before.utf8))
    check(read?[.emby] == ServerAccount(serverId: "e", serverName: "Home", userId: "u", userName: "alex", libraries: ["1"], changedAt: 7) && read?.notifyReady == false,
          "an Emby sign-in from before Jellyfin is kept")
    var both = c
    both[.jellyfin] = ServerAccount(serverId: "j", serverName: "Den", userId: "ju", userName: "sam", libraries: nil, changedAt: 8)
    check((try? JSONEncoder().encode(both)).flatMap { try? JSONDecoder().decode(MediaServerConfig.self, from: $0) } == both, "two of them are stored whole")
    eq([MediaServerSecretKey.token(.emby), MediaServerSecretKey.address(.emby), MediaServerSecretKey.token(.jellyfin)],
       ["mediaserver.emby.token", "mediaserver.emby.address", "mediaserver.jellyfin.token"], "Keychain names never change")
    var noPlex = c
    noPlex.clearPlex()
    check(noPlex.plexServerId == nil && noPlex.plexChangedAt == 0 && noPlex[.emby].connected && noPlex.seerrURL != nil, "signing out of Plex leaves Emby")
    var noEmby = c
    noEmby[.emby] = ServerAccount()
    check(!noEmby[.emby].connected && noEmby[.emby].changedAt == 0 && noEmby.plexServerId == "p", "and the other way round")

    let suite = "aerio-emby-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    eq(MediaSharedStore.accountsSignature(store), "", "nothing to send before anyone signs in")
    var plexOnly = MediaServerConfig()
    plexOnly.plexChangedAt = 9
    store.set(try? JSONEncoder().encode(plexOnly), forKey: MediaSharedStore.configKey)
    eq(MediaSharedStore.accountsSignature(store), "", "nor with Plex alone")
    store.set(try? JSONEncoder().encode(c), forKey: MediaSharedStore.configKey)
    eq(MediaSharedStore.accountsSignature(store), "\(MediaSharedStore.configKey)=7", "an Emby sign-in is")
    store.set(try? JSONEncoder().encode(both), forKey: MediaSharedStore.configKey)
    eq(MediaSharedStore.accountsSignature(store), "\(MediaSharedStore.configKey)=7,jellyfin \(MediaSharedStore.configKey)=8", "and a Jellyfin one, Emby's as it was")
    let doc = MediaSharedStore.current(store)
    check(SharedSetup.serverOf(doc, .jellyfin)?.serverName == "Den" && SharedSetup.serverOf(doc, .jellyfin)?.libraries == nil, "the household hears of each server")
    check(SharedSetup.serverOf(doc, .emby)?.serverId == "e" && SharedSetup.serverOf(doc, .emby)?.libraries == ["1"], "the household hears of the Emby server")
    eq(SharedSetup.seerrKind(doc), "Emby", "and what the request server signs in with")
}

private func continueCopiesTests() {
    var lib = MultiServerLibrary()
    lib.take(ServerRows(tag: "plex", libraries: [], movies: [aMovie("1", tmdb: "5", seen: 10)], shows: [aShow("2", tmdb: "6", seen: 20)]))
    eq(lib.continueCopies(of: "1", isMovie: true, lastViewedAt: 30, onDeck: [:]).map(\.id), ["m:1"], "one server: one entry")
    lib.take(ServerRows(tag: "emby-a", libraries: [], movies: [aMovie("emby-a:7", tmdb: "5", seen: 40)], shows: [aShow("emby-a:8", tmdb: "6", seen: 50)]))
    let movies = lib.continueCopies(of: "1", isMovie: true, lastViewedAt: 30, onDeck: [:])
    check(movies.map(\.id) == ["m:1", "m:emby-a:7"] && movies.map(\.lastViewedAt) == [30, 40], "each server's copy, with its own time")
    let shows = lib.continueCopies(of: "2", isMovie: false, lastViewedAt: 1, onDeck: ["emby-a": [anEpisode("emby-a:9", of: "emby-a:8", 1, 1, seen: 90), anEpisode("emby-a:3", of: "emby-a:4", 1, 1, seen: 99)]])
    check(shows.map(\.id) == ["s:2", "s:emby-a:8"] && shows.map(\.lastViewedAt) == [1, 90], "a show's is that of its newest episode")
}

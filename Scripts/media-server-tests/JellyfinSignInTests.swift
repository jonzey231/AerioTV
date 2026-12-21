// Signing in to Jellyfin step by step, a request server with whichever account it uses, and looking
// for one at the end of first-run setup.

import Foundation

@MainActor func jellyfinSignInTests() async {
    await jellyfinModelTests()
    await jellyfinLeavingTests()
    await seerrConnectorTests()
    requestSearchTests()
    setupWordsTests()
}

@MainActor private final class Door {
    var leaving: () -> Void = {}
    func leave() { leaving() }
}

/// A sign-in under test, and what it handed over.
@MainActor private final class SignInProbe {
    let net: FakeTransport
    private(set) var kept: [(UserServer, UserSignIn)] = []
    private(set) var model: JellyfinSignInModel!

    init(_ net: FakeTransport, pause: @escaping @Sendable () async -> Void = {}) {
        self.net = net
        model = JellyfinSignInModel(JellyfinSignInModel.Host(
            client: { JellyfinClient(transport: net, deviceId: "d", version: "1") },
            signedIn: { [weak self] in self?.kept.append(($0, $1)) },
            pause: pause))
    }

    func after(_ act: (JellyfinSignInModel) -> Void) async {
        act(model)
        await model.job?.value
    }
    func submit() async { await after { $0.submitAddress("192.168.1.20") } }
}

/// A server that answers the questions about a code with `states` in turn, the last one for good.
private func codes(_ states: [Int], refuse: String = "none", asked: Counter = Counter()) -> FakeTransport {
    jellyfinServer { req in
        let path = pathOf(req.url)
        if path.hasSuffix(refuse) { return res(500) }
        guard path.hasSuffix("/QuickConnect/Connect") else { return nil }
        asked.bump()
        let state = states[min(asked.value, states.count) - 1]
        return state == 200 ? nil : state == 0 ? res200(fixtureText("jellyfin/quickconnect-waiting.json")) : res(state)
    }
}

@MainActor private func jellyfinModelTests() async {
    let server = UserServer(id: "7c1d9e5b3a8f4c2e9b6d0f1a2c3e4b5d", name: "Home Jellyfin", address: "http://192.168.1.20:8096")
    let pauses = Counter()
    let p = SignInProbe(codes([0, 503, 200]), pause: { pauses.bump() })
    check(p.model.step == .idle && p.net.requests.isEmpty, "nothing is asked before someone signs in")
    p.model.start()
    eq(p.model.step, .address, "an address first: there is no search of the home network here")
    await p.submit()
    check(p.kept.count == 1 && p.kept[0].0 == server && p.kept[0].1.token == "token-secret" && p.model.step == .idle && !p.model.busy, "signed in with a code")
    eq(pauses.value, 3, "a pause before every question, also after one that got no answer")

    // A code that expires is replaced, up to a limit; then a password is asked for.
    let expiring = SignInProbe(codes([404, 200]))
    await expiring.submit()
    eq(expiring.net.requests.filter { pathOf($0.url).hasSuffix("/Initiate") }.count, 2, "a new code takes an expired one's place")
    eq(expiring.kept.count, 1, "and signs in")
    let forgotten = SignInProbe(codes([404]))
    await forgotten.submit()
    eq(forgotten.net.requests.filter { pathOf($0.url).hasSuffix("/Initiate") }.count, JellyfinSignInModel.maxCodes, "a forgotten screen stops asking")
    guard case .users(let found, let users) = forgotten.model.step else { return check(false, "then users, not \(forgotten.model.step)") }
    check(found == server && users.map(\.name) == ["alex"] && forgotten.model.error == JellyfinCopy.expired, "and says why")
    let issued = Counter()
    let once = SignInProbe(jellyfinServer { req in
        if pathOf(req.url).hasSuffix("/Connect") { return res(404) }
        guard pathOf(req.url).hasSuffix("/Initiate") else { return nil }
        issued.bump()
        return issued.value > 1 ? res(401) : nil
    })
    await once.submit()
    check(once.model.error == nil, "no more codes: a password without a fuss")
    if case .users = once.model.step {} else { check(false, "asks who is watching") }

    let unfinished = SignInProbe(codes([200], refuse: "/AuthenticateWithQuickConnect"))
    await unfinished.submit()
    check(unfinished.model.error == JellyfinCopy.unfinished && unfinished.kept.isEmpty && !unfinished.model.busy, "a code the server then refuses")

    // A server without codes, or that hides its users.
    let plain = SignInProbe(jellyfinServer { pathOf($0.url).hasSuffix("/Enabled") ? res200("false") : nil })
    await plain.submit()
    if case .users(_, let users) = plain.model.step { eq(users.count, 1, "no codes: the server's users") } else { check(false, "no codes: users") }
    check(!plain.net.requests.contains { pathOf($0.url).hasSuffix("/Initiate") }, "and no code is asked for")
    await plain.after { $0.signIn(server, userName: "alex", password: "wrong") }
    eq(plain.model.error, "Jellyfin did not accept that name and password. Check them and try again.", "a wrong password")
    await plain.after { $0.signIn(server, userName: " alex ", password: "right") }
    eq(plain.kept.count, 1, "the right one")
    let hidden = SignInProbe(jellyfinServer { pathOf($0.url).hasSuffix("/Enabled") ? res200("false") : pathOf($0.url).hasSuffix("/Users/Public") ? res200("[]") : nil })
    await hidden.submit()
    eq(hidden.model.step, .password(server, userName: nil), "hidden users still sign in by name")
    let gone = SignInProbe(jellyfinServer { pathOf($0.url).hasSuffix("/Public") && $0.url.contains("Users") || $0.url.contains("Quick") ? res(500) : nil })
    await gone.submit()
    eq(gone.model.error, "Could not reach Home Jellyfin. Check that it is on, then try again.", "a server that went away")
    let silent = SignInProbe(FakeTransport { _ in nil })
    await silent.submit()
    eq(silent.model.error, "No Jellyfin server answered at that address. Check it and try again.", "no server there")
}

@MainActor private func jellyfinLeavingTests() async {
    /// Waits for the code, which is then on screen for good.
    func waiting() async -> SignInProbe {
        let p = SignInProbe(codes([0]), pause: { try? await Task.sleep(nanoseconds: 2_000_000) })
        p.model.submitAddress("192.168.1.20")
        for _ in 0..<2_000 { if case .quickCode = p.model.step { break }; try? await Task.sleep(nanoseconds: 1_000_000) }
        return p
    }
    let p = await waiting()
    guard case .quickCode(let server, let shown) = p.model.step else { return check(false, "the code is shown, not \(p.model.step)") }
    check(server.name == "Home Jellyfin" && shown == "868 726" && p.model.hint(signedIn: false) == JellyfinCopy.codeHint, "the server and its code")
    let first = p.model.job
    await p.after { $0.usePassword(server) }
    await first?.value
    if case .users = p.model.step {} else { check(false, "a password instead, not \(p.model.step)") }
    var asked = p.net.requests.count
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(p.net.requests.count == asked && p.model.error == nil, "the code is no longer asked about")
    p.model.leave()
    if case .users = p.model.step {} else { check(false, "leaving the page keeps a step that asks nothing") }

    let left = await waiting()
    let job = left.model.job
    left.model.leave()
    await job?.value
    asked = left.net.requests.count
    try? await Task.sleep(nanoseconds: 20_000_000)
    check(left.model.step == .idle && left.net.requests.count == asked && left.kept.isEmpty, "leaving the page stops waiting for a code")
    let busy = SignInProbe(jellyfinServer())
    busy.model.submitAddress("192.168.1.20")
    busy.model.leave()
    check(busy.model.step == .idle && !busy.model.busy, "and anything under way")

    // Leaving while any one question is out: its late answer signs nobody in and asks nothing more.
    for path in ["/System/Info/Public", "/QuickConnect/Enabled", "/QuickConnect/Initiate", "/QuickConnect/Connect", "/Users/AuthenticateWithQuickConnect"] {
        let door = Door()
        let inner = codes([200])
        let net = FakeTransport { req in
            if pathOf(req.url) == path { await door.leave() }
            return await inner.reply(req)
        }
        let leaving = SignInProbe(net)
        door.leaving = { leaving.model.cancel() }
        await leaving.submit()
        check(leaving.kept.isEmpty && leaving.model.step == .idle && leaving.model.error == nil && !leaving.model.busy, "left during \(path)")
        check(net.last.map { pathOf($0.url) == path } == true, "nothing is asked after \(path)")
    }
    // The same while a new code replaces an expired one, and while users are read.
    for (states, path, nth) in [([404], "/QuickConnect/Initiate", 2), ([404], "/Users/Public", 1)] {
        let door = Door()
        let seen = Counter()
        let inner = codes(states)
        let net = FakeTransport { req in
            if pathOf(req.url) == path { seen.bump(); if seen.value == nth { await door.leave() } }
            return await inner.reply(req)
        }
        let leaving = SignInProbe(net)
        door.leaving = { leaving.model.cancel() }
        await leaving.submit()
        check(leaving.model.step == .idle && leaving.model.error == nil && net.last.map { pathOf($0.url) == path } == true, "left during \(path), time \(nth)")
    }
}

/// A request server set up for `type`, that takes the accounts named in `takes`.
private func requestServer(_ type: Int?, takes: [String]) -> FakeTransport {
    FakeTransport { req in
        let path = pathOf(req.url)
        if path.hasSuffix("/settings/public") { return res200(type.map { #"{"initialized":true,"mediaServerType":\#($0)}"# } ?? #"{"initialized":true}"#) }
        let who = path.hasSuffix("/auth/plex") ? "plex" : bodyObject(req)?["username"] as? String ?? ""
        guard path.contains("/auth/"), takes.contains(who) else { return res(403) }
        return MediaHTTPResponse(status: 200, body: "{}", setCookie: "connect.sid=\(who); Path=/")
    }
}

private func seerrConnectorTests() async {
    let home = "http://192.168.1.5:5055", main = "https://r.example.test"
    func connector(_ net: FakeTransport, plex: Bool = false, _ names: [ServerKind: String]) -> SeerrConnector {
        SeerrConnector(transport: net, plexToken: plex ? "plex-secret" : nil, userNames: names)
    }
    func paths(_ net: FakeTransport) -> [String] { net.requests.map { pathOf($0.url).replacingOccurrences(of: "/api/v1", with: "") } }

    // Plex alone costs and says exactly what it always has.
    let plex = requestServer(1, takes: ["plex"])
    eq(await connector(plex, plex: true, [:]).connect(.plex, urls: [home, main]), .connected(session: "connect.sid=plex", with: .plex), "Plex")
    eq(paths(plex), ["/auth/plex"], "one call")
    let refusing = requestServer(1, takes: [])
    eq(await connector(refusing, plex: true, [:]).connect(.plex, urls: [home, main]), .failed("The request server did not accept this Plex account.", needs: nil), "a Plex account refused")
    eq(paths(refusing), ["/auth/plex", "/auth/plex"], "at both addresses, and nothing more is asked")
    eq(await connector(FakeTransport { _ in nil }, plex: true, [:]).connect(.plex, urls: [home]), .failed("Could not reach the request server.", needs: nil), "no answer")

    // One other server: its account, its password in the body alone.
    for (kind, type) in [(ServerKind.jellyfin, 2), (.emby, 3)] {
        let net = requestServer(type, takes: ["sam"])
        eq(await connector(net, [kind: "sam"]).connect(kind, password: "pw-secret", urls: [main]), .connected(session: "connect.sid=sam", with: kind), "with \(kind.label)")
        check(paths(net) == ["/auth/jellyfin"] && !net.last!.url.contains("secret"), "where Seerr takes both")
        let wrong = requestServer(type, takes: [])
        eq(await connector(wrong, [kind: "sam"]).connect(kind, password: "x", urls: [main]), .failed("The server did not accept this \(kind.label) account.", needs: nil), "a wrong password")
    }
    // An address that does not answer: the next is tried.
    let away = FakeTransport { req in req.url.hasPrefix("https://r") ? MediaHTTPResponse(status: 200, body: "{}", setCookie: "connect.sid=1; Path=/") : nil }
    eq(await connector(away, [.jellyfin: "sam"]).connect(.jellyfin, urls: [home, main]), .connected(session: "connect.sid=1", with: .jellyfin), "away from home")

    // A server of another kind says which, and no password goes to it when that can be known first.
    let both: [ServerKind: String] = [.emby: "alex", .jellyfin: "sam"]
    let jelly = requestServer(2, takes: ["alex", "sam"])
    eq(await connector(jelly, both).connect(.emby, password: "emby-pw", urls: [main]),
       .failed("This request server uses Jellyfin. Enter your Jellyfin password to sign in.", needs: .jellyfin), "it uses the other one")
    eq(paths(jelly), ["/settings/public"], "no password was sent")
    eq(await connector(jelly, both).connect(.jellyfin, password: "pw", urls: [main]), .connected(session: "connect.sid=sam", with: .jellyfin), "the right one")
    let quiet = requestServer(nil, takes: ["alex"])
    eq(await connector(quiet, both).connect(.emby, password: "pw", urls: [main]), .connected(session: "connect.sid=alex", with: .emby), "one that does not say is tried")
    let plexed = requestServer(1, takes: ["plex"])
    eq(await connector(plexed, plex: true, [.jellyfin: "sam"]).connect(.jellyfin, password: "pw", urls: [main]), .connected(session: "connect.sid=plex", with: .plex), "one that uses Plex is signed in to with Plex")
    eq(await connector(requestServer(2, takes: ["sam"]), plex: true, [.jellyfin: "sam"]).connect(.plex, urls: [main]),
       .failed("This request server uses Jellyfin. Enter your Jellyfin password to sign in.", needs: .jellyfin), "Plex refused by a Jellyfin one")
    for (type, message) in [(4, "Finish setting up the request server first."), (1, "This request server uses Plex. Sign in to Plex to use it."),
                            (3, "This request server uses Emby, not Jellyfin."), (nil, "This request server cannot sign in with Jellyfin. It needs Seerr or Jellyseerr.")] as [(Int?, String)] {
        eq(await connector(requestServer(type, takes: []), [.jellyfin: "sam"]).connect(.jellyfin, password: "x", urls: [main]), .failed(message, needs: nil), message)
    }
    let none = requestServer(2, takes: ["sam"])
    eq(await connector(none, [:]).connect(.jellyfin, password: "x", urls: [main]), .failed("Sign in to Jellyfin first.", needs: nil), "no such account here")
    eq(await connector(none, [.emby: ""]).connect(.plex, urls: [main]), .failed("Sign in to Plex first.", needs: nil), "nor Plex")
    check(none.requests.isEmpty, "nothing is asked then")
    let guarded = FakeTransport { _ in MediaHTTPResponse(status: 200, body: "<html>sign in</html>") }
    if case .failed(let why, _) = await connector(guarded, [.jellyfin: "sam"]).connect(.jellyfin, urls: [main]) { check(!why.isEmpty, "something in front answered: \(why)") } else { check(false, "a page is no sign-in") }

    // Signing in again.
    eq(await connector(requestServer(2, takes: ["sam"]), both).renew(.jellyfin, password: "pw", urls: [home, main]), .connected(session: "connect.sid=sam", with: .jellyfin), "again")
    let stale = requestServer(2, takes: [])
    eq(await connector(stale, both).renew(.jellyfin, password: "x", urls: [home, main]), .failed("The server did not accept this Jellyfin account.", needs: nil), "refused")
    eq(paths(stale), ["/auth/jellyfin"], "once: the password is not sent again")
    eq(await connector(stale, [:]).renew(.emby, password: "x", urls: [main]), .failed("Sign in to Emby first.", needs: nil), "without that account")

    // Whose password to ask for.
    func asks(_ via: ServerKind?, _ asked: ServerKind?, _ signedIn: Set<ServerKind>) -> ServerKind? { SeerrConnector.passwordKind(via: via, asked: asked, signedIn: signedIn) }
    check(asks(nil, nil, [.plex, .emby]) == nil && asks(nil, nil, []) == nil, "Plex needs none")
    eq(asks(nil, nil, [.emby, .jellyfin]), .emby, "the first server signed in to")
    eq(asks(nil, .jellyfin, [.plex, .emby, .jellyfin]), .jellyfin, "the one the request server named")
    eq(asks(nil, .jellyfin, [.emby]), .emby, "unless it is signed out since")
    check(asks(.plex, .emby, [.emby]) == nil && asks(.jellyfin, nil, [.plex]) == .jellyfin, "one connected already keeps its own")
}

private func requestSearchTests() {
    var s = RequestSearch()
    check(!s.begin(beside: ["plex"], connected: true) && !s.searching, "one connected already is not looked for")
    check(s.begin(beside: ["plex"], connected: false) && s.searching, "looked for once a server is signed in to")
    check(!s.begin(beside: ["plex", "emby-1"], connected: false), "one search at a time")
    check(s.end(nil, beside: ["plex", "emby-1"], connected: false) && !s.searching, "a server added meanwhile is looked beside too")
    check(s.begin(beside: ["plex", "emby-1"], connected: false) && !s.end(nil, beside: ["plex", "emby-1"], connected: false) && s.missed, "nothing found")
    check(!s.begin(beside: ["emby-1", "plex"], connected: false), "which stands while the servers are the same")
    check(s.begin(beside: ["plex", "emby-1", "jellyfin-1"], connected: false), "and not when there is another")
    check(!s.end("http://r", beside: ["plex"], connected: false) && s.found == "http://r" && !s.missed, "found")
    check(!s.begin(beside: ["plex"], connected: false), "one found stands")
    s.decline()
    check(s.found == nil && s.missed && s.declined, "not now")
    check(s.begin(beside: ["emby-2"], connected: false) && !s.declined, "another server is another chance")
    check(!s.end("http://r", beside: ["emby-2"], connected: true) && s.found == nil, "one connected during the search is the one used")
    var t = RequestSearch()
    _ = t.begin(beside: ["plex"], connected: false)
    _ = t.end("http://r", beside: ["plex"], connected: false)
    t.use()
    check(t.found == nil && !t.missed, "used")
}

private func setupWordsTests() {
    eq(MediaSetupCopy.signInAlso(.jellyfin), "Also Sign In to Jellyfin", "another server")
    eq(MediaSetupCopy.password(.jellyfin), "Jellyfin Password", "the password field")
    eq(MediaSetupCopy.requestsOn(.jellyfin), "Requests are on. Signed in with your Jellyfin account.", "requests")
    eq(MediaSetupCopy.sameAccountQuestion(others: false), "Does everyone use the same Plex account?", "Plex alone reads as it was")
    check(!MediaSetupCopy.sameAccountQuestion(others: true).contains("Plex"), "with another server Plex is not named alone")
    let server = UserServer(id: "s", name: "Den", address: "http://a")
    check(ServerSignInCopy.hint(.quickCode(server, "1"), .jellyfin, signedIn: false)?.contains("Quick Connect") == true, "a code says where to enter it")
    check(ServerSignInCopy.hint(.address, .jellyfin, signedIn: false)?.contains("jellyfin.example.com") == true, "an example address")
    check(!JellyfinCopy.usePassword.isEmpty, "a password instead")
}

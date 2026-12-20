// PlexMediaSession: the server-neutral session the library, player and watch code talk to.

import Foundation

/// Uses the session only through the protocol, as the app's library and player code do.
private func readAll(_ s: any MediaServerSession) async -> [String] {
    let libraries = await s.libraries()
    let page = await s.libraryPage("1", start: 0, size: 10)
    let item = await s.item("107")
    let episodes = await s.episodes(showKey: "201")
    let deck = await s.onDeck()
    let recent = await s.recentlyAdded(libraryKey: "1")
    let recentEpisodes = await s.recentEpisodes(libraryKey: "2")
    let intro = await s.introMarker("2010101")
    let timeline = await s.timeline("107", state: "stopped", positionMs: 1, durationMs: 2)
    let watched = await s.markWatched("107", watched: true)
    return ["libraries \(libraries?.count ?? -1)", "page \(page?.items.count ?? -1)", "item \(item?.title ?? "-")",
            "episodes \(episodes?.count ?? -1)", "deck \(deck?.count ?? -1)", "recent \(recent?.count ?? -1)",
            "recentEpisodes \(recentEpisodes?.count ?? -1)", "intro \(intro?.startMs ?? -1)",
            "timeline \(timeline)", "watched \(watched)"]
}

func sessionTests() async {
    let fake = FakeTransport { req in
        switch pathOf(req.url) {
        case "/library/sections": return res200(fixtureText("plex-sections.json"))
        case "/library/sections/1/all", "/library/sections/1/recentlyAdded": return res200(fixtureText("plex-movies-page.json"))
        case "/library/sections/2/all": return res200(fixtureText("plex-recent-episodes.json"))
        case "/library/metadata/107": return res200(#"{"MediaContainer":{"Metadata":[{"ratingKey":"107","type":"movie","title":"The Long Weekend"}]}}"#)
        case "/library/metadata/201/allLeaves": return res200(fixtureText("plex-all-leaves.json"))
        case "/library/onDeck": return res200(fixtureText("plex-ondeck.json"))
        case "/library/metadata/2010101": return res200(fixtureText("plex-episode-intro.json"))
        case "/:/timeline", "/:/scrobble": return res200("")
        default: return nil
        }
    }
    let client = PlexClient(transport: fake, clientId: "client-1")
    let away = PlexLink(connection: PlexConnection(uri: "https://away.test:32400", local: false, relay: false), serverHasPass: false)
    let session = PlexMediaSession(client: client, link: away, token: "srv-token", serverId: "mock-server", libraryKeys: ["1"])
    eq(session.serverId, "mock-server", "session server id")
    eq(session.libraryKeys, ["1"], "session libraries")
    eq(session.route, .remote, "route from the address")
    eq(session.serverHasPass, false, "pass from the link")
    eq(await readAll(session), ["libraries 2", "page 2", "item The Long Weekend", "episodes 4", "deck 2", "recent 2",
                                "recentEpisodes 3", "intro 5000", "timeline true", "watched true"], "every read goes to Plex")
    check(fake.requests.allSatisfy { $0.headers["X-Plex-Token"] == "srv-token" && $0.url.hasPrefix("https://away.test:32400/") },
          "every call uses the session's token and address")
    eq(session.playbackURL(partKey: "/library/parts/1/f.mkv")?.absoluteString, "https://away.test:32400/library/parts/1/f.mkv", "play address")
    let tc = session.transcodeURL(ratingKey: "107", maxKbps: 4000, sessionId: "abc")?.absoluteString ?? ""
    eq(queryOf(tc, "maxVideoBitrate"), "4000", "transcode bitrate")
    eq(queryOf(tc, "session"), "abc", "transcode session")
    check(session.posterURL(thumb: "/t", width: 200)?.absoluteString.contains("width=200&height=300") == true, "poster size")
    eq(session.playbackHeaders["X-Plex-Token"], "srv-token", "playback token header")
    if case .explain(let why)? = session.fixFor(cannotPlayHere: false, httpStatus: 403, alreadyTranscoding: false) {
        check(why.contains("away from home"), "a refusal away from home explains the pass")
    } else { check(false, "a 403 away from home is explained") }
    eq(session.fixFor(cannotPlayHere: true, httpStatus: 0, alreadyTranscoding: false), .useTranscode, "cannot play here: transcode")
    let home = PlexMediaSession(client: client, link: PlexLink(connection: PlexConnection(uri: "http://h", local: true, relay: true), serverHasPass: true),
                                token: "t", serverId: "s", libraryKeys: nil)
    eq(home.route, .relay, "a relay address is the relay route")
    eq(home.serverHasPass, true, "server pass")
    check(home.libraryKeys == nil, "all libraries")
    let down = PlexMediaSession(client: PlexClient(transport: FakeTransport { _ in nil }, clientId: "c"), link: away, token: "t", serverId: "s", libraryKeys: nil)
    eq(await readAll(down), ["libraries -1", "page -1", "item -", "episodes -1", "deck -1", "recent -1", "recentEpisodes -1", "intro -1",
                             "timeline false", "watched false"], "an unreachable server reads as nothing")
}

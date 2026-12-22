import Foundation

/// Where the Plex account services live. Only test builds point these elsewhere.
struct PlexEndpoints: Sendable {
    var account = "https://plex.tv"
    var resources = "https://clients.plex.tv"
    /// Plex's own catalog, where the account's watchlist lives.
    var discover = "https://discover.provider.plex.tv"
}

/// What plex.tv said about an account's servers.
enum PlexServerList: Sendable, Equatable {
    case servers([PlexServer])
    /// plex.tv said no to the token.
    case refused
    /// No answer, or one that could not be read.
    case unanswered
}

/// A connection that answered, and what the server says about itself.
struct PlexLink: Sendable, Equatable {
    let connection: PlexConnection
    let serverHasPass: Bool
}

/// Plex requests. Tokens travel in the X-Plex-Token header, never in an address.
/// `clientId` is a random id kept for this install; Plex ties the sign-in to it.
struct PlexClient: Sendable {
    static let product = "AerioTV"
    #if os(tvOS)
    static let platform = "tvOS"
    #else
    static let platform = "iOS"
    #endif
    private static let library = "com.plexapp.plugins.library"
    private static let probeTimeout: TimeInterval = 4
    private static let requestTimeout: TimeInterval = 15

    let transport: MediaTransport
    let endpoints: PlexEndpoints
    let clientId: String

    init(transport: MediaTransport, endpoints: PlexEndpoints = PlexEndpoints(), clientId: String) {
        self.transport = transport
        self.endpoints = endpoints
        self.clientId = clientId
    }

    func createPin() async -> PlexPin? {
        await ok("POST", "\(endpoints.account)/api/v2/pins", token: nil).flatMap(PlexParser.pin)
    }

    /// The account token once the code has been entered, otherwise nil.
    func checkPin(_ pin: PlexPin) async -> String? {
        await ok("GET", "\(endpoints.account)/api/v2/pins/\(pin.id)", token: nil, extra: ["code": pin.code]).flatMap(PlexParser.pinToken)
    }

    func account(token: String) async -> PlexAccount? {
        await ok("GET", "\(endpoints.account)/api/v2/user", token: token).flatMap(PlexParser.account)
    }

    /// Nil when Plex could not be reached, so it is not shown as "you have no servers".
    func servers(token: String) async -> [PlexServer]? {
        if case .servers(let list) = await serverList(token: token) { return list }
        return nil
    }

    /// The servers, or whether plex.tv said no to the token (signed out elsewhere, revoked) or did not
    /// answer: only the last is worth asking again.
    func serverList(token: String) async -> PlexServerList {
        guard let response = await send("GET", "\(endpoints.resources)/api/v2/resources?includeHttps=1&includeRelay=1", token: token) else {
            return .unanswered
        }
        if response.status == 401 || response.status == 403 { return .refused }
        guard (200...299).contains(response.status), let list = PlexParser.servers(response.body) else { return .unanswered }
        return .servers(list)
    }

    /// How long a better-ranked address that has not answered yet is waited for once a worse one has.
    static let connectGrace: UInt64 = 750_000_000
    private static let graceOver = -1

    /// Tries every address at once and returns the best one that answered, or nil. Trying them
    /// together keeps an unreachable home address from delaying the one that works; once one has
    /// answered, a better one is waited for a moment (`connectGrace`), not its whole timeout.
    func connect(_ server: PlexServer) async -> PlexLink? {
        let ordered = PlexAccess.preferred(server.connections)
        var answers = [Int: String?]()
        var waiting = false, waited = false
        return await withTaskGroup(of: (Int, String?).self) { group in
            for (i, c) in ordered.enumerated() {
                group.addTask { (i, await ok("GET", "\(c.uri)/", token: server.accessToken, timeout: Self.probeTimeout)) }
            }
            for await (i, body) in group {
                if i == Self.graceOver { waited = true } else { answers[i] = .some(body) }
                // The best address wins; wait only for the ones ranked above any that answered, and
                // after the grace not even for those.
                for rank in 0..<ordered.count {
                    guard let seen = answers[rank] else {
                        if waited { continue } else { break }
                    }
                    if let body = seen {
                        group.cancelAll()
                        return PlexLink(connection: ordered[rank], serverHasPass: PlexParser.serverHasPass(body))
                    }
                }
                if !waiting, answers.values.contains(where: { $0 != nil }) {
                    waiting = true
                    group.addTask {
                        try? await Task.sleep(nanoseconds: Self.connectGrace)
                        return (Self.graceOver, nil)
                    }
                }
            }
            return nil
        }
    }

    func libraries(_ link: PlexLink, token: String) async -> [ServerLibrary]? {
        await ok("GET", "\(link.connection.uri)/library/sections", token: token).map(PlexParser.libraries)
    }

    func libraryPage(_ link: PlexLink, token: String, libraryKey: String, start: Int, size: Int) async -> ServerPage? {
        await page(link, token, "/library/sections/\(enc(libraryKey))/all?sort=titleSort&includeGuids=1&X-Plex-Container-Start=\(start)&X-Plex-Container-Size=\(size)")
    }

    /// Titles the account is part way through or is up next in, newest first.
    func continueWatching(_ link: PlexLink, token: String) async -> [ServerItem]? {
        await page(link, token, "/library/onDeck?includeGuids=1&X-Plex-Container-Start=0&X-Plex-Container-Size=50")?.items
    }

    /// Recently added movies and shows.
    func recentlyAdded(_ link: PlexLink, token: String, libraryKey: String) async -> [ServerItem]? {
        await page(link, token, "/library/sections/\(enc(libraryKey))/recentlyAdded?includeGuids=1&X-Plex-Container-Start=0&X-Plex-Container-Size=30")?.items
    }

    /// The episodes added to a show library, newest first.
    func recentEpisodes(_ link: PlexLink, token: String, libraryKey: String) async -> [ServerItem]? {
        await page(link, token, "/library/sections/\(enc(libraryKey))/all?type=4&sort=addedAt:desc&X-Plex-Container-Start=0&X-Plex-Container-Size=200")?.items
    }

    func introMarker(_ link: PlexLink, token: String, ratingKey: String) async -> IntroMarker? {
        await ok("GET", "\(link.connection.uri)/library/metadata/\(enc(ratingKey))?includeMarkers=1", token: token).flatMap(PlexParser.intro)
    }

    /// One movie or episode, with the file to play.
    func item(_ link: PlexLink, token: String, ratingKey: String) async -> ServerItem? {
        await page(link, token, "/library/metadata/\(enc(ratingKey))?includeGuids=1")?.items.first
    }

    /// Every episode of a show, in season and episode order.
    func episodes(_ link: PlexLink, token: String, showKey: String) async -> [ServerItem]? {
        await page(link, token, "/library/metadata/\(enc(showKey))/allLeaves")?.items
            .filter { $0.type == .episode }
            .sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
    }

    /// Where this account is in a title. `state` is "playing", "paused" or "stopped".
    func timeline(_ link: PlexLink, token: String, ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        let path = "/:/timeline?ratingKey=\(enc(ratingKey))&key=\(enc("/library/metadata/\(ratingKey)"))&identifier=\(Self.library)&state=\(state)&time=\(positionMs)&duration=\(durationMs)"
        return await ok("GET", link.connection.uri + path, token: token) != nil
    }

    func markWatched(_ link: PlexLink, token: String, ratingKey: String, watched: Bool) async -> Bool {
        let action = watched ? "scrobble" : "unscrobble"
        return await ok("GET", "\(link.connection.uri)/:/\(action)?identifier=\(Self.library)&key=\(enc(ratingKey))", token: token) != nil
    }

    /// Address of the original file. Send `playbackHeaders` with it.
    func playbackURL(_ link: PlexLink, partKey: String) -> URL? { URL(string: link.connection.uri + partKey) }

    /// A stream Plex prepares for this device when the original file cannot play here. Direct
    /// stream is on, so Plex keeps video and audio it can and converts only the rest. Send
    /// `playbackHeaders` with it; the token is never in the address.
    func transcodeURL(_ link: PlexLink, ratingKey: String, session: String, maxKbps: Int = 20_000) -> URL? {
        URL(string: "\(link.connection.uri)/video/:/transcode/universal/start.m3u8?hasMDE=1" +
            "&path=\(enc("/library/metadata/\(ratingKey)"))&mediaIndex=0&partIndex=0&protocol=hls" +
            "&fastSeek=1&directPlay=0&directStream=1&videoQuality=100&maxVideoBitrate=\(maxKbps)" +
            "&session=\(enc(session))&X-Plex-Platform=\(Self.platform)&X-Plex-Product=\(Self.product)" +
            "&X-Plex-Client-Identifier=\(enc(clientId))")
    }

    /// Address of a poster scaled by the server, so a grid does not download full-size art. The
    /// token goes in `playbackHeaders`.
    func posterURL(_ link: PlexLink, thumb: String, width: Int) -> URL? {
        URL(string: "\(link.connection.uri)/photo/:/transcode?width=\(width)&height=\(width * 3 / 2)&minSize=1&url=\(enc(thumb))")
    }

    /// The account's watchlist, or nil when Plex could not be reached.
    func watchlist(token: String) async -> [PlexWatch]? {
        await ok("GET", "\(endpoints.discover)/library/sections/watchlist/all?includeGuids=1&X-Plex-Container-Start=0&X-Plex-Container-Size=500", token: token)
            .map(PlexParser.watchlist)
    }

    /// Titles in Plex's catalog that match `query`, for finding the id a title is watchlisted by.
    func catalogSearch(token: String, query: String) async -> [PlexWatch]? {
        await ok("GET", "\(endpoints.discover)/library/search?query=\(enc(query))&limit=12&searchTypes=movies,tv&includeGuids=1", token: token)
            .map(PlexParser.watchlist)
    }

    func setWatchlisted(token: String, discoverKey: String, on: Bool) async -> Bool {
        let action = on ? "addToWatchlist" : "removeFromWatchlist"
        return await ok("PUT", "\(endpoints.discover)/actions/\(action)?ratingKey=\(enc(discoverKey))", token: token) != nil
    }

    func playbackHeaders(token: String) -> [String: String] {
        ["X-Plex-Token": token, "X-Plex-Client-Identifier": clientId, "X-Plex-Product": Self.product]
    }

    private func page(_ link: PlexLink, _ token: String, _ path: String) async -> ServerPage? {
        await ok("GET", link.connection.uri + path, token: token).flatMap(PlexParser.page)
    }

    private func ok(_ method: String, _ url: String, token: String?, extra: [String: String] = [:], timeout: TimeInterval = PlexClient.requestTimeout) async -> String? {
        guard let response = await send(method, url, token: token, extra: extra, timeout: timeout) else { return nil }
        return (200...299).contains(response.status) ? response.body : nil
    }

    private func send(_ method: String, _ url: String, token: String?, extra: [String: String] = [:], timeout: TimeInterval = PlexClient.requestTimeout) async -> MediaHTTPResponse? {
        var headers = ["Accept": "application/json", "X-Plex-Client-Identifier": clientId,
                       "X-Plex-Product": Self.product, "X-Plex-Platform": Self.platform]
        if let token { headers["X-Plex-Token"] = token }
        for (k, v) in extra { headers[k] = v }
        return await transport.send(MediaHTTPRequest(method: method, url: url, headers: headers, timeout: timeout))
    }

    private func enc(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

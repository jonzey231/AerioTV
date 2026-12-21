import Foundation

/// Jellyfin requests, checked against real 10.11 and 12 servers (see the fixtures' README).
///
/// The token travels in the Authorization header, never in an address. It is the only form used:
/// Jellyfin 12 refuses Emby's headers, which Jellyfin kept until then. The API root is the server's
/// address itself; `base` only trims it.
///
/// `deviceId` names this install. Jellyfin keeps one sign-in per user and device and ends the last
/// one when another is made, but the app copies sign-ins: to other profiles, and to other devices
/// through sync. So every sign-in is made as a `newDevice` and no copy is ever ended by a later one.
/// A token works whatever device sends it. For the same reason the app never calls Jellyfin's own
/// sign-out, which would end every copy.
/// Ported from the Android app (core/media/jellyfin/JellyfinClient.kt).
struct JellyfinClient: UserServerClient {
    static let root = ""
    private static let requestTimeout: TimeInterval = 15
    private static let listFields = "ProviderIds,DateCreated"
    /// Only the poster's tag, and the account's play state.
    private static let listExtras = "enableImageTypes=Primary&imageTypeLimit=1&enableUserData=true"
    private static let deck = 50
    /// A watchlist longer than this is shown in part.
    private static let favoritesLimit = 500

    let transport: MediaTransport
    let deviceId: String
    let version: String
    var newDevice: @Sendable () -> String = { UUID().uuidString }

    static func base(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    // MARK: Before and while signing in

    func serverInfo(_ address: String) async -> UserServerInfo? {
        await ok("GET", "\(Self.base(address))/System/Info/Public", token: nil, timeout: EmbyClient.probeTimeout).flatMap(JellyfinParser.serverInfo)
    }

    /// None unless the server's owner chose to show them.
    func publicUsers(_ address: String) async -> [ServerUser]? {
        await ok("GET", "\(Self.base(address))/Users/Public", token: nil).flatMap(JellyfinParser.users)
    }

    func signIn(_ address: String, userName: String, password: String) async -> UserSignIn? {
        await ok("POST", "\(Self.base(address))/Users/AuthenticateByName", token: nil, body: ["Username": userName, "Pw": password],
                 device: newDevice()).flatMap(JellyfinParser.signIn)
    }

    /// Whether the server lets a device sign in with a code; nil when it did not answer.
    func quickConnectOffered(_ address: String) async -> Bool? {
        await ok("GET", "\(Self.base(address))/QuickConnect/Enabled", token: nil).flatMap(JellyfinParser.enabled)
    }

    /// A new code to approve in another Jellyfin app, which signs in the device that asked for it;
    /// nil when the server is away or does not offer it.
    func newCode(_ address: String) async -> JellyfinCode? {
        await ok("POST", "\(Self.base(address))/QuickConnect/Initiate", token: nil, device: newDevice()).flatMap(JellyfinParser.code)
    }

    func codeState(_ address: String, _ code: JellyfinCode) async -> JellyfinCode.State {
        guard let answer = await send("GET", "\(Self.base(address))/QuickConnect/Connect?secret=\(enc(code.secret))", token: nil) else { return .unreachable }
        if answer.status == 404 || answer.status == 401 { return .gone }
        guard (200...299).contains(answer.status) else { return .unreachable }
        return JellyfinParser.approved(answer.body) ? .approved : .waiting
    }

    /// Trades an approved code for a sign-in. A code works once.
    func signIn(_ address: String, code: JellyfinCode) async -> UserSignIn? {
        await ok("POST", "\(Self.base(address))/Users/AuthenticateWithQuickConnect", token: nil, body: ["Secret": code.secret])
            .flatMap(JellyfinParser.signIn)
    }

    // MARK: Libraries

    func libraries(_ base: String, token: String, userId: String) async -> [ServerLibrary]? {
        await ok("GET", "\(base)/UserViews?userId=\(enc(userId))&includeExternalContent=false", token: token).flatMap(JellyfinParser.libraries)
    }

    func libraryPage(_ base: String, token: String, userId: String, libraryKey: String, start: Int, size: Int) async -> ServerPage? {
        await ok("GET", "\(base)/Items?userId=\(enc(userId))&parentId=\(enc(libraryKey))&recursive=true&includeItemTypes=Movie,Series" +
            "&fields=\(Self.listFields)&sortBy=SortName&sortOrder=Ascending&startIndex=\(start)&limit=\(size)&\(Self.listExtras)",
            token: token).flatMap(JellyfinParser.page)
    }

    /// One movie or episode, with the file to play.
    func item(_ base: String, token: String, userId: String, id: String) async -> ServerItem? {
        await ok("GET", "\(base)/Items/\(enc(id))?userId=\(enc(userId))", token: token).flatMap(JellyfinParser.one)
    }

    /// Every episode of a show, in season and episode order.
    func episodes(_ base: String, token: String, userId: String, showId: String) async -> [ServerItem]? {
        JellyfinParser.inOrder(await ok("GET", "\(base)/Shows/\(enc(showId))/Episodes?userId=\(enc(userId))&fields=\(Self.listFields)&\(Self.listExtras)",
                                        token: token).flatMap(JellyfinParser.page))
    }

    /// Episodes the account is part way through, then the ones up next. Nil only when neither answered.
    func onDeck(_ base: String, token: String, userId: String) async -> [ServerItem]? {
        async let resume = ok("GET", "\(base)/UserItems/Resume?userId=\(enc(userId))&includeItemTypes=Episode&fields=\(Self.listFields)" +
            "&limit=\(Self.deck)&\(Self.listExtras)", token: token).flatMap(JellyfinParser.page)?.items
        // Part-way episodes come from Resume, so Next Up need not repeat them.
        async let next = ok("GET", "\(base)/Shows/NextUp?userId=\(enc(userId))&enableResumable=false&fields=\(Self.listFields)" +
            "&limit=\(Self.deck)&\(Self.listExtras)", token: token).flatMap(JellyfinParser.page)?.items
        let (started, upNext) = await (resume, next)
        return JellyfinParser.deck(started, upNext)
    }

    /// The latest additions to a library: its movies and shows, or its episodes.
    func latest(_ base: String, token: String, userId: String, libraryKey: String, episodes: Bool) async -> [ServerItem]? {
        await ok("GET", "\(base)/Items/Latest?userId=\(enc(userId))&parentId=\(enc(libraryKey))" +
            "&includeItemTypes=\(episodes ? "Episode" : "Movie,Series")&groupItems=false&limit=\(episodes ? 200 : 40)" +
            "&fields=\(Self.listFields)&\(Self.listExtras)", token: token).flatMap(JellyfinParser.list)
    }

    /// The intro the server has marked, when a plugin or its owner did.
    func introMarker(_ base: String, token: String, id: String) async -> IntroMarker? {
        await ok("GET", "\(base)/MediaSegments/\(enc(id))?includeSegmentTypes=Intro", token: token).flatMap(JellyfinParser.introSegment)
    }

    // MARK: Playback

    func report(_ event: ServerPlayEvent, _ base: String, token: String, id: String, play: ServerPlays.Play, positionMs: Int64, paused: Bool) async -> Bool {
        var body: [String: Any] = ["ItemId": id, "PlaySessionId": play.id, "PositionTicks": positionMs * JellyfinParser.ticksPerMs]
        if event != .stop {
            body["PlayMethod"] = play.transcoding ? "Transcode" : "DirectPlay"
            body["IsPaused"] = paused
            body["CanSeek"] = true
        }
        return await ok("POST", base + event.rawValue, token: token, body: body) != nil
    }

    /// Ends this device's transcode for a play session, so the server stops encoding at once.
    @discardableResult
    func stopEncoding(_ base: String, token: String, playSessionId: String) async -> Bool {
        await ok("DELETE", "\(base)/Videos/ActiveEncodings?deviceId=\(enc(deviceId))&playSessionId=\(enc(playSessionId))", token: token) != nil
    }

    func markWatched(_ base: String, token: String, userId: String, id: String, watched: Bool) async -> Bool {
        await ok(watched ? "POST" : "DELETE", "\(base)/UserPlayedItems/\(enc(id))?userId=\(enc(userId))", token: token) != nil
    }

    /// The account's favorite movies and shows, which the app shows as its watchlist.
    func favorites(_ base: String, token: String, userId: String) async -> [ServerItem]? {
        await ok("GET", "\(base)/Items?userId=\(enc(userId))&recursive=true&includeItemTypes=Movie,Series&filters=IsFavorite" +
            "&fields=\(Self.listFields)&limit=\(Self.favoritesLimit)&\(Self.listExtras)", token: token).flatMap(JellyfinParser.page)?.items
    }

    func setFavorite(_ base: String, token: String, userId: String, id: String, on: Bool) async -> Bool {
        await ok(on ? "POST" : "DELETE", "\(base)/UserFavoriteItems/\(enc(id))?userId=\(enc(userId))", token: token) != nil
    }

    /// An HLS stream the server prepares for this device, at no more than `maxKbps`. Send `headers`
    /// with it; the token is never in the address. The server insists on a media source: a title's
    /// first one has the title's own id.
    func transcodeURL(_ base: String, id: String, playSessionId: String, maxKbps: Int) -> URL? {
        URL(string: "\(base)/Videos/\(enc(id))/master.m3u8?mediaSourceId=\(enc(id))&deviceId=\(enc(deviceId))&playSessionId=\(enc(playSessionId))" +
            "&videoCodec=h264&audioCodec=aac&videoBitRate=\(maxKbps * 1000)&audioBitRate=192000&maxAudioChannels=2" +
            "&enableAutoStreamCopy=true")
    }

    /// Address of a poster scaled by the server; `thumb` already names the image and its tag.
    func posterURL(_ base: String, thumb: String, width: Int) -> URL? {
        URL(string: base + thumb + (thumb.contains("?") ? "&" : "?") + "maxWidth=\(width)&quality=90")
    }

    /// Who is asking, and with `token` the sign-in, in the one form every Jellyfin version takes.
    func headers(token: String?) -> [String: String] { headers(token: token, device: deviceId) }

    private func headers(token: String?, device: String) -> [String: String] {
        ["Authorization": "MediaBrowser " + (token.map { "Token=\"\(enc($0))\", " } ?? "") +
            "Client=\"\(EmbyClient.product)\", Device=\"\(PlexClient.platform)\", DeviceId=\"\(enc(device))\", Version=\"\(enc(version))\""]
    }

    private func send(_ method: String, _ url: String, token: String?, body: [String: Any]? = nil,
                      timeout: TimeInterval = JellyfinClient.requestTimeout, device: String? = nil) async -> MediaHTTPResponse? {
        let all = headers(token: token, device: device ?? deviceId).merging(["Accept": "application/json"]) { mine, _ in mine }
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return await transport.send(MediaHTTPRequest(method: method, url: url, headers: all, body: data, timeout: timeout))
    }

    private func ok(_ method: String, _ url: String, token: String?, body: [String: Any]? = nil,
                    timeout: TimeInterval = JellyfinClient.requestTimeout, device: String? = nil) async -> String? {
        guard let answer = await send(method, url, token: token, body: body, timeout: timeout, device: device),
              (200...299).contains(answer.status) else { return nil }
        return answer.body
    }

    private func enc(_ value: String) -> String { JellyfinParser.enc(value) }
}

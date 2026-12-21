import Foundation

/// Emby requests (sources in the test fixtures' README). The token travels in the X-Emby-Token
/// header, never in an address. `deviceId` is this install's id: Emby lists the device under it.
/// Ported from the Android app (core/media/emby/EmbyClient.kt).
struct EmbyClient: Sendable {
    static let product = "AerioTV"
    static let probeTimeout: TimeInterval = 4
    private static let requestTimeout: TimeInterval = 15
    // Emby lists leave out a title's year, play count and last-played date unless asked for them by
    // name. Without the date, Continue Watching cannot order Emby titles and a server position
    // never wins over local progress.
    private static let listFields = "ProviderIds,DateCreated,ProductionYear,UserDataPlayCount,UserDataLastPlayedDate"
    private static let deck = 50
    /// A watchlist longer than this is shown in part.
    private static let favoritesLimit = 500

    let transport: MediaTransport
    let deviceId: String
    let version: String

    /// The API root of a server address, "<address>/emby".
    static func base(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        return text.lowercased().hasSuffix("/emby") ? text : text + "/emby"
    }

    // MARK: Before and while signing in

    /// What the server says about itself, before anyone signs in. Also the reachability probe.
    func serverInfo(_ address: String) async -> EmbyServerInfo? {
        await ok("GET", "\(Self.base(address))/System/Info/Public", token: nil, timeout: Self.probeTimeout).flatMap(EmbyParser.serverInfo)
    }

    /// The users the server shows on its sign-in screen; nil when it did not answer.
    func publicUsers(_ address: String) async -> [EmbyServerUser]? {
        await ok("GET", "\(Self.base(address))/Users/Public", token: nil).flatMap(EmbyParser.users)
    }

    /// Signs in with a name and password. The password is sent once and never kept.
    func signIn(_ address: String, userName: String, password: String) async -> EmbySignIn? {
        await ok("POST", "\(Self.base(address))/Users/AuthenticateByName", token: nil, body: ["Username": userName, "Pw": password])
            .flatMap(EmbyParser.signIn)
    }

    /// Joins a server found through Emby Connect: trades the server's access key for its own user
    /// and token. Nil when the server refused or did not answer.
    func connectExchange(_ address: String, server: EmbyConnectServer, account: EmbyConnectAccount) async -> EmbySignIn? {
        let base = Self.base(address)
        guard let own = await ok("GET", "\(base)/Connect/Exchange?format=json&ConnectUserId=\(enc(account.userId))", token: server.accessKey)
            .flatMap(EmbyParser.connectExchanged), !Task.isCancelled else { return nil }
        let name = await ok("GET", "\(base)/Users/\(enc(own.userId))", token: own.token).flatMap(EmbyParser.userName) ?? ""
        return EmbySignIn(token: own.token, userId: own.userId, userName: name, serverId: server.id)
    }

    // MARK: Libraries

    func libraries(_ base: String, token: String, userId: String) async -> [ServerLibrary]? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Views?IncludeExternalContent=false", token: token).flatMap(EmbyParser.libraries)
    }

    func libraryPage(_ base: String, token: String, userId: String, libraryKey: String, start: Int, size: Int) async -> ServerPage? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Items?ParentId=\(enc(libraryKey))&Recursive=true&IncludeItemTypes=Movie,Series" +
            "&Fields=\(Self.listFields)&SortBy=SortName&SortOrder=Ascending&StartIndex=\(start)&Limit=\(size)" +
            "&EnableImageTypes=Primary&ImageTypeLimit=1&EnableUserData=true", token: token).flatMap(EmbyParser.page)
    }

    /// One movie or episode, with the file to play.
    func item(_ base: String, token: String, userId: String, id: String) async -> ServerItem? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Items/\(enc(id))?Fields=\(Self.listFields),MediaSources,Overview", token: token)
            .flatMap(EmbyParser.one)
    }

    /// Every episode of a show, in season and episode order.
    func episodes(_ base: String, token: String, userId: String, showId: String) async -> [ServerItem]? {
        await ok("GET", "\(base)/Shows/\(enc(showId))/Episodes?UserId=\(enc(userId))&Fields=\(Self.listFields)&EnableUserData=true", token: token)
            .flatMap(EmbyParser.page)?.items
            .filter { $0.type == .episode }
            .sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
    }

    /// Episodes the account is part way through, then the ones up next: Emby keeps these as two
    /// lists where Plex has one. Nil only when neither answered.
    func onDeck(_ base: String, token: String, userId: String) async -> [ServerItem]? {
        async let resume = ok("GET", "\(base)/Users/\(enc(userId))/Items/Resume?IncludeItemTypes=Episode&Fields=\(Self.listFields)" +
            "&Limit=\(Self.deck)&EnableUserData=true", token: token).flatMap(EmbyParser.page)?.items
        async let next = ok("GET", "\(base)/Shows/NextUp?UserId=\(enc(userId))&Fields=\(Self.listFields)" +
            "&Limit=\(Self.deck)&EnableUserData=true", token: token).flatMap(EmbyParser.page)?.items
        let (started, upNext) = await (resume, next)
        if started == nil && upNext == nil { return nil }
        let first = (started ?? []).filter { $0.type == .episode }.sorted { $0.lastViewedAt > $1.lastViewedAt }
        let seen = Set(first.map(\.ratingKey))
        return first + (upNext ?? []).filter { $0.type == .episode && !seen.contains($0.ratingKey) }
    }

    /// The latest additions to a library: its movies and shows, or its episodes.
    func latest(_ base: String, token: String, userId: String, libraryKey: String, episodes: Bool) async -> [ServerItem]? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Items/Latest?ParentId=\(enc(libraryKey))" +
            "&IncludeItemTypes=\(episodes ? "Episode" : "Movie,Series")&GroupItems=false&Limit=\(episodes ? 200 : 40)" +
            "&Fields=\(Self.listFields)&EnableImageTypes=Primary&EnableUserData=true", token: token).flatMap(EmbyParser.list)
    }

    func introMarker(_ base: String, token: String, userId: String, id: String) async -> IntroMarker? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Items/\(enc(id))?Fields=Chapters", token: token).flatMap(EmbyParser.intro)
    }

    // MARK: Playback

    enum PlayEvent: String, Sendable {
        /// Emby opens a play session.
        case start = "/Sessions/Playing"
        case progress = "/Sessions/Playing/Progress"
        /// Emby keeps the position as the resume point.
        case stop = "/Sessions/Playing/Stopped"
    }

    func report(_ event: PlayEvent, _ base: String, token: String, id: String, play: EmbyPlays.Play, positionMs: Int64, paused: Bool) async -> Bool {
        var body: [String: Any] = ["ItemId": id, "PlaySessionId": play.id, "PositionTicks": positionMs * EmbyParser.ticksPerMs,
                                   "PlayMethod": play.transcoding ? "Transcode" : "DirectPlay"]
        if event != .stop {
            body["IsPaused"] = paused
            body["CanSeek"] = true
        }
        if event == .progress { body["EventName"] = paused ? "Pause" : "TimeUpdate" }
        return await ok("POST", base + event.rawValue, token: token, body: body) != nil
    }

    /// Ends this device's transcode for a play session, so the server stops encoding at once.
    @discardableResult
    func stopEncoding(_ base: String, token: String, playSessionId: String) async -> Bool {
        await ok("DELETE", "\(base)/Videos/ActiveEncodings?DeviceId=\(enc(deviceId))&PlaySessionId=\(enc(playSessionId))", token: token) != nil
    }

    func markWatched(_ base: String, token: String, userId: String, id: String, watched: Bool) async -> Bool {
        await ok(watched ? "POST" : "DELETE", "\(base)/Users/\(enc(userId))/PlayedItems/\(enc(id))", token: token) != nil
    }

    /// The account's favorite movies and shows, which the app shows as its watchlist.
    func favorites(_ base: String, token: String, userId: String) async -> [ServerItem]? {
        await ok("GET", "\(base)/Users/\(enc(userId))/Items?Recursive=true&IncludeItemTypes=Movie,Series&Filters=IsFavorite" +
            "&Fields=\(Self.listFields)&EnableImageTypes=Primary&ImageTypeLimit=1&Limit=\(Self.favoritesLimit)", token: token)
            .flatMap(EmbyParser.page)?.items
    }

    func setFavorite(_ base: String, token: String, userId: String, id: String, on: Bool) async -> Bool {
        await ok(on ? "POST" : "DELETE", "\(base)/Users/\(enc(userId))/FavoriteItems/\(enc(id))", token: token) != nil
    }

    /// An HLS stream the server prepares for this device, at no more than `maxKbps`. Send `headers`
    /// with it; the token is never in the address.
    func transcodeURL(_ base: String, id: String, playSessionId: String, maxKbps: Int) -> URL? {
        URL(string: "\(base)/Videos/\(enc(id))/master.m3u8?DeviceId=\(enc(deviceId))&PlaySessionId=\(enc(playSessionId))" +
            "&VideoCodec=h264&AudioCodec=aac&VideoBitRate=\(maxKbps * 1000)&AudioBitRate=192000&MaxAudioChannels=2" +
            "&EnableAutoStreamCopy=true")
    }

    /// Address of a poster scaled by the server; `thumb` already names the image and its tag.
    func posterURL(_ base: String, thumb: String, width: Int) -> URL? {
        URL(string: base + thumb + (thumb.contains("?") ? "&" : "?") + "MaxWidth=\(width)&Quality=90")
    }

    /// Who is asking, in the form Emby's own clients send, and the token in its own header.
    func headers(token: String?) -> [String: String] {
        var out = ["X-Emby-Authorization": "MediaBrowser Client=\"\(Self.product)\", Device=\"\(PlexClient.platform)\", " +
            "DeviceId=\"\(enc(deviceId))\", Version=\"\(enc(version))\""]
        if let token { out["X-Emby-Token"] = token }
        return out
    }

    private func ok(_ method: String, _ url: String, token: String?, body: [String: Any]? = nil,
                    timeout: TimeInterval = EmbyClient.requestTimeout) async -> String? {
        let all = headers(token: token).merging(["Accept": "application/json"]) { mine, _ in mine }
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        guard let response = await transport.send(MediaHTTPRequest(method: method, url: url, headers: all, body: data, timeout: timeout)),
              (200...299).contains(response.status) else { return nil }
        return response.body
    }

    private func enc(_ value: String) -> String { EmbyParser.enc(value) }
}

/// Finding and joining an Emby server while signing in. Nothing here is kept.
extension EmbyClient {
    /// The server at an address the person typed. Nil when nothing there answers as an Emby server.
    func server(at typed: String) async -> EmbyServer? {
        guard let address = EmbyAddress.normalize(typed), let info = await serverInfo(address) else { return nil }
        return EmbyServer(id: info.id, name: info.name, address: address)
    }

    /// Joins a server of an Emby Connect account: the home address first, then the one away from
    /// home, each checked to be that server. Nil when neither answered or the server refused.
    func join(_ server: EmbyConnectServer, account: EmbyConnectAccount) async -> (server: EmbyServer, signIn: EmbySignIn)? {
        for address in [server.localAddress, server.remoteAddress].compactMap({ $0.flatMap(EmbyAddress.normalize) }) {
            guard let info = await serverInfo(address), info.id.lowercased() == server.id.lowercased() else { continue }
            // The person left meanwhile: do not sign in behind their back.
            if Task.isCancelled { return nil }
            guard let signIn = await connectExchange(address, server: server, account: account) else { return nil }
            return (EmbyServer(id: server.id, name: server.name, address: address), signIn)
        }
        return nil
    }
}

/// Emby Connect, Emby's own account service: sign in with a code entered at emby.media/pin, then
/// list the account's servers. Shapes from Emby's official clients; see the fixtures' README.
/// Nothing is kept: the Connect token is used once to list servers and join one, after which only
/// that server's own token is stored. Ported from the Android app (core/media/emby/EmbyConnect.kt).
struct EmbyConnect: Sendable {
    static let service = "https://connect.emby.media/service"
    /// Where the person enters the code.
    static let pinPage = "emby.media/pin"

    enum PinState: Sendable, Equatable { case waiting, confirmed, expired }

    let transport: MediaTransport
    let deviceId: String
    let version: String

    /// A new code for this device, or nil when Emby Connect did not answer.
    func createPin() async -> EmbyPin? {
        await ok("POST", "/pin", form: [("deviceId", deviceId)]).flatMap(EmbyParser.pinCreated)
    }

    /// Whether `pin` has been entered; nil when there was no answer (try again).
    func check(_ pin: EmbyPin) async -> PinState? {
        guard let body = await ok("GET", "/pin?\(encode([("deviceId", pin.deviceId), ("pin", pin.code)]))") else { return nil }
        guard let entered = EmbyParser.pinConfirmed(body) else { return .expired }
        return entered ? .confirmed : .waiting
    }

    /// The account behind an entered code.
    func account(_ pin: EmbyPin) async -> EmbyConnectAccount? {
        await ok("POST", "/pin/authenticate", form: [("deviceId", pin.deviceId), ("pin", pin.code)]).flatMap(EmbyParser.pinExchanged)
    }

    /// The servers `account` can use; nil when Emby Connect did not answer.
    func servers(_ account: EmbyConnectAccount) async -> [EmbyConnectServer]? {
        await ok("GET", "/servers?\(encode([("userId", account.userId)]))", userToken: account.token).flatMap(EmbyParser.connectServers)
    }

    private func ok(_ method: String, _ path: String, form: [(String, String)]? = nil, userToken: String? = nil) async -> String? {
        var headers = ["Accept": "application/json", "X-Application": "\(EmbyClient.product)/\(version)"]
        if form != nil { headers["Content-Type"] = "application/x-www-form-urlencoded" }
        if let userToken { headers["X-Connect-UserToken"] = userToken }
        let request = MediaHTTPRequest(method: method, url: Self.service + path, headers: headers, body: form.map { Data(encode($0).utf8) })
        guard let response = await transport.send(request), (200...299).contains(response.status) else { return nil }
        return response.body
    }

    private func encode(_ fields: [(String, String)]) -> String {
        fields.map { "\($0.0)=\(EmbyParser.enc($0.1))" }.joined(separator: "&")
    }
}

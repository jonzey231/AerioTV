import Foundation

/// The discover lists. `path` is the server's own.
enum SeerrList: String, Sendable, CaseIterable {
    case trending = "trending"
    case popularMovies = "movies"
    case popularShows = "tv"
    case upcomingMovies = "movies/upcoming"
    case upcomingShows = "tv/upcoming"
}

enum SeerrSignIn: Sendable, Equatable {
    case ok(session: String)
    /// The server answered and said no.
    case refused
    /// A protection page in front of the server answered instead of it.
    case blocked
    case unreachable
}

enum SeerrRequestResult: Sendable, Equatable { case sent, alreadyRequested, notAllowed, signedOut, failed }

/// Calls to one request server. `baseURL` comes from `SeerrAddress`.
struct SeerrClient: Sendable {
    private static let timeout: TimeInterval = 15
    private static let reachTimeout: TimeInterval = 2.5
    private static let requestCount = 30

    let transport: MediaTransport
    let baseURL: String

    func signIn(plexToken: String) async -> SeerrSignIn {
        await signIn("/auth/plex", ["authToken": plexToken])
    }

    /// Signs in with the Emby account. The password is sent once and never kept. Seerr and
    /// Jellyseerr take Emby's sign-in at the Jellyfin address.
    func signIn(embyUser: String, password: String) async -> SeerrSignIn {
        await signIn("/auth/jellyfin", ["username": embyUser, "password": password])
    }

    /// Which media server the request server is set up for (`MediaServerCopy.seerrRefusedEmby`).
    func mediaServerType() async -> Int? {
        guard let r = await send("GET", "/settings/public", session: nil), (200...299).contains(r.status) else { return nil }
        return SeerrParser.mediaServerType(r.body)
    }

    private func signIn(_ path: String, _ fields: [String: String]) async -> SeerrSignIn {
        let body = try? JSONSerialization.data(withJSONObject: fields)
        guard let response = await send("POST", path, session: nil, body: body) else { return .unreachable }
        let session = Self.sessionCookie(response.setCookie)
        if (200...299).contains(response.status), let session { return .ok(session: session) }
        if response.body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") || response.body.contains("error code: 1010") { return .blocked }
        return .refused
    }

    /// The `connect.sid=...` pair from a `Set-Cookie` header, without its attributes.
    static func sessionCookie(_ header: String?) -> String? {
        guard let header, let range = header.range(of: "connect.sid=") else { return nil }
        let rest = header[range.lowerBound...]
        return String(rest.prefix(while: { $0 != ";" && $0 != "," }))
    }

    func list(_ list: SeerrList, session: String, page: Int = 1) async -> SeerrPage? {
        await read("/discover/\(list.rawValue)?page=\(page)", session)
    }

    func search(_ query: String, session: String, page: Int = 1) async -> SeerrPage? {
        // The server rejects '+' for a space.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let q = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        return await read("/search?query=\(q)&page=\(page)", session)
    }

    func recommendations(tmdbId: Int, isMovie: Bool, session: String) async -> SeerrPage? {
        await read("/\(isMovie ? "movie" : "tv")/\(tmdbId)/recommendations", session)
    }

    /// The server's id for the keyword called exactly `name`, or nil.
    func keywordId(_ name: String, session: String) async -> Int? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let q = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        guard let r = await send("GET", "/search/keyword?query=\(q)", session: session), (200...299).contains(r.status) else { return nil }
        return SeerrParser.keywordId(r.body, name: name)
    }

    /// The id of the studio called exactly `name`, or nil.
    func companyId(_ name: String, session: String) async -> Int? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let q = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        guard let r = await send("GET", "/search/company?query=\(q)", session: session), (200...299).contains(r.status) else { return nil }
        return SeerrParser.keywordId(r.body, name: name)
    }

    func movies(keywordId: Int, session: String) async -> SeerrPage? {
        await read("/discover/movies?keywords=\(keywordId)", session)
    }

    /// The most popular titles from a studio or network.
    func byBrand(_ brand: Brand, session: String, page: Int = 1) async -> SeerrPage? {
        await read("/discover/\(brand.isStudio ? "movies/studio" : "tv/network")/\(brand.id)?page=\(page)", session)
    }

    func detail(tmdbId: Int, isMovie: Bool, session: String) async -> SeerrDetail? {
        let path = isMovie ? "/movie/\(tmdbId)" : "/tv/\(tmdbId)"
        guard let r = await send("GET", path, session: session), (200...299).contains(r.status) else { return nil }
        return SeerrParser.detail(r.body, isMovie: isMovie)
    }

    /// This user's own requests, newest first, or nil when they could not be read.
    func myRequests(session: String) async -> [SeerrRequestItem]? {
        guard let me = await send("GET", "/auth/me", session: session), (200...299).contains(me.status),
              let id = SeerrParser.userId(me.body) else { return nil }
        // Without requestedBy an administrator is sent everyone's requests.
        guard let r = await send("GET", "/request?take=\(Self.requestCount)&sort=added&requestedBy=\(id)", session: session),
              (200...299).contains(r.status) else { return nil }
        return SeerrParser.requests(r.body)
    }

    /// Whether this address answers at all, quickly. Used to choose between the two addresses.
    func reachable() async -> Bool {
        guard let r = await send("GET", "/status", session: nil, timeout: Self.reachTimeout) else { return false }
        return (200...299).contains(r.status)
    }

    func signedOut(session: String) async -> Bool {
        let status = await send("GET", "/auth/me", session: session)?.status
        return status == 401 || status == 403
    }

    /// `seasons` is for shows only; nil asks for every season.
    func request(tmdbId: Int, isMovie: Bool, seasons: [Int]?, session: String) async -> SeerrRequestResult {
        var body: [String: Any] = ["mediaType": isMovie ? "movie" : "tv", "mediaId": tmdbId]
        if !isMovie {
            if let seasons { body["seasons"] = seasons } else { body["seasons"] = "all" }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let r = await send("POST", "/request", session: session, body: data) else { return .failed }
        switch r.status {
        case 200, 201: return .sent
        // 202: nothing left to request.
        case 202, 409: return .alreadyRequested
        case 401: return .signedOut
        case 403: return .notAllowed
        default: return .failed
        }
    }

    private func read(_ path: String, _ session: String) async -> SeerrPage? {
        guard let r = await send("GET", path, session: session), (200...299).contains(r.status) else { return nil }
        return SeerrParser.page(r.body)
    }

    private func send(_ method: String, _ path: String, session: String?, body: Data? = nil, timeout: TimeInterval = SeerrClient.timeout) async -> MediaHTTPResponse? {
        var headers = ["Accept": "application/json"]
        if let session { headers["Cookie"] = session }
        return await transport.send(MediaHTTPRequest(method: method, url: "\(baseURL)/api/v1\(path)", headers: headers, body: body, timeout: timeout))
    }
}

import Foundation

// MARK: - Server Snapshot
// Thread-safe value-type snapshot of ServerConnection properties.
// SwiftData models must only be accessed on the main actor; this struct
// captures everything needed so network calls can run freely on background
// threads without touching the model.

struct ServerSnapshot: Sendable {
    let id: UUID
    let type: ServerType
    let baseURL: String
    let username: String
    let password: String
    let apiKey: String
    /// v1.6.20: per-server Dispatcharr auth header shape, captured from
    /// `ServerConnection.dispatcharrHeaderMode`. Lets background-thread
    /// network code construct DispatcharrAPI clients with the auto-
    /// detected header shape instead of falling back to the default
    /// (which would 401 on Dispatcharr builds that require dual headers).
    let dispatcharrAuthMode: DispatcharrAuthHeaderMode
    /// v1.6.20: effective per-server User-Agent. Captured here so the
    /// snapshot-based DispatcharrAPI constructions surface the right
    /// device label in the admin Stats panel without round-tripping
    /// back to the model on a background thread.
    let userAgent: String
    /// BOTH of the server's own hosts (public base + LAN local), for the
    /// image trust boundary - see ServerConnection.ownHosts.
    let ownHosts: Set<String>
}

extension ServerConnection {
    /// Snapshot server properties on the MainActor for safe cross-isolation use.
    @MainActor var snapshot: ServerSnapshot {
        // Feed the image trust registry every time a server is snapshotted -
        // covers resolveURL/resolveImageURL callers that only carry the one
        // fetch-time base URL.
        VODService.registerOwnHosts(ownHosts)
        return ServerSnapshot(
            id: id,
            type: type,
            baseURL: effectiveBaseURL,
            username: username,
            password: effectivePassword,
            apiKey: effectiveApiKey,
            dispatcharrAuthMode: dispatcharrHeaderMode,
            userAgent: effectiveUserAgent,
            ownHosts: ownHosts
        )
    }
}

// MARK: - VOD Service
// Unified interface to fetch VOD content from XC or Dispatcharr sources.

final class VODService {

    // MARK: - Own-host trust registry (v1.7.9 blank-covers fix)

    /// Every configured server's OWN hosts (public base + LAN local),
    /// registered from main-actor code (ServerConnection.snapshot,
    /// AuthPosterImage) and read by the static URL validators on any thread.
    /// Grows within a session as servers are snapshotted; only ever contains
    /// hosts the USER configured, so widening the trust set is safe.
    private static let ownHostsLock = NSLock()
    // nonisolated(unsafe) is truthful here: every access goes through
    // ownHostsLock (register/known below are the only touch points).
    nonisolated(unsafe) private static var ownHostsRegistry: Set<String> = []

    static func registerOwnHosts(_ hosts: Set<String>) {
        guard !hosts.isEmpty else { return }
        ownHostsLock.lock()
        ownHostsRegistry.formUnion(hosts)
        ownHostsLock.unlock()
    }

    static func knownOwnHosts() -> Set<String> {
        ownHostsLock.lock()
        defer { ownHostsLock.unlock() }
        return ownHostsRegistry
    }

    /// Hosts on the TMDB CDN that we know are safe to fetch directly
    /// without auth. These are anonymous public endpoints.
    private static let allowedExternalImageHosts: Set<String> = [
        "image.tmdb.org",
        "www.themoviedb.org",
        "themoviedb.org"
    ]

    /// v1.6.23: validates an absolute URL string before returning it,
    /// to defuse the SSRF risk a malicious server could exploit by
    /// emitting URLs that point at the user's LAN or localhost. The
    /// rule:
    ///
    /// - Only `http` / `https` schemes are accepted. Reject `file://`,
    ///   `data://`, `javascript:`, etc.
    /// - Same-host-as-server URLs are always allowed (the user's own
    ///   Dispatcharr / Xtream box is in the trust boundary by
    ///   definition).
    /// - Public CDNs in `allowedExternalImageHosts` are allowed
    ///   (TMDB image hosts).
    /// - Loopback (127/8, ::1) and link-local (169.254/16, fe80::/10)
    ///   are rejected even if the user's server happens to be on the
    ///   same machine, because we already covered "same host as
    ///   server" above.
    /// - RFC-1918 ranges (10/8, 172.16/12, 192.168/16) are allowed
    ///   ONLY when the host matches the user's configured server
    ///   host. This permits LAN-only Dispatcharr deployments while
    ///   blocking attacker-controlled servers from probing arbitrary
    ///   LAN IPs.
    ///
    /// Returns nil on rejection. Caller should fall back to a
    /// placeholder image or skip the fetch.
    static func validateAbsoluteURL(_ url: URL, serverHost: String?, serverHosts: Set<String> = []) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        guard let host = url.host?.lowercased() else { return nil }

        // Always allow the user's own server (LAN or public, doesn't
        // matter; same trust boundary). `serverHosts` carries BOTH of the
        // server's own hosts (public base + LAN local) so an RFC-1918 cover
        // URL from the server's own LAN address is not rejected while the
        // app happens to be routed via WAN (v1.7.9 blank-covers regression,
        // second defect: the single-host check below only knew the one
        // fetch-time host).
        if let serverHost = serverHost?.lowercased(), host == serverHost {
            return url
        }
        if serverHosts.contains(host) {
            return url
        }
        // Registry of every configured server's own hosts (public + LAN),
        // populated from the main actor (ServerConnection.snapshot /
        // AuthPosterImage). Lets resolveURL/resolveImageURL - whose callers
        // only carry the ONE fetch-time base - accept the server's other
        // host without threading a Set through every call site.
        if Self.knownOwnHosts().contains(host) {
            return url
        }
        // Always allow well-known public image CDNs.
        if allowedExternalImageHosts.contains(host) {
            return url
        }
        // Block loopback and link-local explicitly.
        if isLoopbackHost(host) || isLinkLocalHost(host) {
            return nil
        }
        // Block private network ranges. (RFC-1918 + IPv6 ULA.)
        if isPrivateNetworkHost(host) {
            return nil
        }
        // Public host that isn't in our explicit allow-list: permit.
        // We can't enumerate every legitimate CDN; the threat model
        // is server-side SSRF probing, which the loopback / private-
        // network blocks already handle.
        return url
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        if host == "localhost" { return true }
        if host == "::1" { return true }
        if host.hasPrefix("127.") {
            return parseIPv4Octets(host) != nil
        }
        return false
    }

    private static func isLinkLocalHost(_ host: String) -> Bool {
        if host.hasPrefix("169.254.") {
            return parseIPv4Octets(host) != nil
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("[fe80:") {
            return true
        }
        return false
    }

    private static func isPrivateNetworkHost(_ host: String) -> Bool {
        guard let octets = parseIPv4Octets(host) else {
            // IPv6 ULA fc00::/7
            if host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("[fc") || host.hasPrefix("[fd") {
                return true
            }
            return false
        }
        // 10.0.0.0/8
        if octets[0] == 10 { return true }
        // 172.16.0.0/12
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        // 192.168.0.0/16
        if octets[0] == 192 && octets[1] == 168 { return true }
        return false
    }

    private static func parseIPv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard let n = Int(part), (0...255).contains(n) else { return nil }
            octets.append(n)
        }
        return octets
    }

    private static func resolveURL(_ raw: String, base: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            // v1.6.23: server-provided absolute URL. Validate scheme
            // and host before trusting it. The server's own host is
            // extracted from the configured baseURL so LAN-only
            // Dispatcharr setups (192.168.x.x) work for their own
            // server's URLs but not for arbitrary LAN probes.
            guard let url = URL(string: raw) else { return nil }
            let serverHost = URL(string: base)?.host
            return validateAbsoluteURL(url, serverHost: serverHost)
        }
        let separator = raw.hasPrefix("/") ? "" : "/"
        return URL(string: base + separator + raw)
    }

    /// v1.6.12: image-aware variant of `resolveURL` that recognises
    /// raw TMDB image paths (e.g. `/9wF...PUw.jpg`) and rewrites them
    /// to the public TMDB CDN at `image.tmdb.org`. Three input shapes
    /// are accepted:
    ///
    /// - **Full URL** (`http(s)://…`), passed through unchanged.
    /// - **Bare TMDB path** (single-segment leading slash, common
    ///   image extension), prepended with `https://image.tmdb.org/t/p/<size>`.
    /// - **Anything else**, treated as Dispatcharr-relative and joined
    ///   with the server `base`, mirroring `resolveURL`.
    ///
    /// The TMDB CDN is anonymous and CORS-open; no API key needed for
    /// image fetches, which is why this path bypasses the auth
    /// headers Aerio uses for the Dispatcharr proxy.
    ///
    /// `size` defaults to `w1280` (TMDB's "1280-pixel-wide" preset),
    /// the right size for backdrops on iPad/Apple TV. Callers
    /// rendering smaller artwork (square posters, list rows) can pass
    /// `w500` or `w342` to save bandwidth.
    static func resolveImageURL(_ raw: String,
                                base: String,
                                size: String = "w1280") -> URL? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            // v1.6.23: validate absolute URLs against the trust
            // boundary. Same logic as `resolveURL`: only the user's
            // own server host or a known public CDN is trusted.
            // Loopback / link-local / RFC-1918 ranges are rejected
            // unless they match the configured server host.
            guard let url = URL(string: raw) else { return nil }
            let serverHost = URL(string: base)?.host
            return validateAbsoluteURL(url, serverHost: serverHost)
        }
        // TMDB heuristic: single-segment path with an image extension.
        // TMDB poster/backdrop paths are flat (`/abc.jpg`, never
        // `/some/subdir/abc.jpg`). A bare filename without leading `/`
        // is also a TMDB candidate (some serializers strip the slash).
        let leading = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        let isImageExt = leading.hasSuffix(".jpg")
            || leading.hasSuffix(".jpeg")
            || leading.hasSuffix(".png")
            || leading.hasSuffix(".webp")
        if isImageExt && !leading.contains("/") {
            return URL(string: "https://image.tmdb.org/t/p/\(size)/\(leading)")
        }
        let separator = raw.hasPrefix("/") ? "" : "/"
        return URL(string: base + separator + raw)
    }

    /// Format `duration_secs` into the "1h 45m" / "45m" string the
    /// VOD detail view expects. Returns empty when the input is nil
    /// or non-positive so the view's `if !duration.isEmpty` guard
    /// keeps the row hidden.
    private static func formatDuration(seconds: Int?) -> String {
        guard let s = seconds, s > 0 else { return "" }
        let hours = s / 3600
        let minutes = (s % 3600) / 60
        if hours > 0 {
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    /// Best-available release date string for a Dispatcharr VOD item.
    /// Tries (in order): `customProperties.releaseDate`,
    /// `customProperties.firstAirDate`, then the typed `year` column
    /// stringified. Empty when nothing usable is present, the detail
    /// view's `releaseYear` computed property handles that gracefully.
    private static func bestReleaseDate(custom: DispatcharrVODCustomProperties?,
                                        year: Int?) -> String {
        if let d = custom?.releaseDate, !d.isEmpty { return d }
        if let d = custom?.firstAirDate, !d.isEmpty { return d }
        if let y = year, y > 0 { return String(y) }
        return ""
    }

    // MARK: - Movies

    static func fetchMovies(from server: ServerSnapshot) async throws -> ([VODMovie], [VODCategory]) {
        switch server.type {
        case .xtreamCodes:    return try await xcMovies(server: server)
        case .dispatcharrAPI: return try await dispatcharrMovies(server: server)
        case .m3uPlaylist:    return ([], [])
        }
    }

    // MARK: - Series

    static func fetchSeries(from server: ServerSnapshot) async throws -> ([VODSeries], [VODCategory]) {
        switch server.type {
        case .xtreamCodes:    return try await xcSeries(server: server)
        case .dispatcharrAPI: return try await dispatcharrSeries(server: server)
        case .m3uPlaylist:    return ([], [])
        }
    }

    /// `existing` is the slim list-time `VODSeries` from
    /// `VODDisplayItem.series`. Dispatcharr's path uses it as the
    /// fallback for fields not in `provider-info` (or when the
    /// network call fails); Xtream / M3U ignore it. Optional with a
    /// `nil` default so legacy callers keep compiling unchanged.
    static func fetchSeriesDetail(seriesID: String,
                                   from server: ServerSnapshot,
                                   existing: VODSeries? = nil) async throws -> VODSeries? {
        switch server.type {
        case .xtreamCodes:    return try await xcSeriesDetail(seriesID: seriesID, server: server)
        case .dispatcharrAPI: return try await dispatcharrSeriesDetail(seriesID: seriesID,
                                                                       server: server,
                                                                       existing: existing)
        case .m3uPlaylist:    return nil
        }
    }

    /// v1.6.12: per-movie metadata enrichment. The list endpoint
    /// returns slim typed columns; the rich data (cast, director,
    /// backdrop, full release date, runtime) only comes from
    /// Dispatcharr's `provider-info` action, which lazily refreshes
    /// from the upstream Xtream provider on first call. Returns a
    /// new `VODMovie` with the rich fields layered on top of the
    /// existing one. Caller is expected to render `existing` first
    /// (instant) and replace it with this when the network fetch
    /// returns.
    ///
    /// Xtream is a no-op, it already populates everything from
    /// `getVODInfo`. M3U returns the existing movie unchanged.
    static func fetchMovieDetail(existing: VODMovie, from server: ServerSnapshot) async -> VODMovie {
        switch server.type {
        case .dispatcharrAPI:
            return (try? await dispatcharrMovieDetail(existing: existing, server: server)) ?? existing
        case .xtreamCodes, .m3uPlaylist:
            return existing
        }
    }

    // MARK: - Xtream Codes, Movies

    private static func xcMovies(server: ServerSnapshot) async throws -> ([VODMovie], [VODCategory]) {
        let api = XtreamCodesAPI(baseURL: server.baseURL,
                                  username: server.username, password: server.password)
        async let catsTask = api.getVODCategories()
        async let streamsTask = api.getVODStreams()

        let rawCats = (try? await catsTask) ?? []
        let streams = try await streamsTask

        let catMap = Dictionary(uniqueKeysWithValues: rawCats.map { ($0.id, $0.name) })
        var vodCats = rawCats.map { VODCategory(id: $0.id, name: $0.name) }

        let movies: [VODMovie] = streams.map { item in
            let catName = catMap[item.categoryID ?? ""] ?? "Uncategorized"
            let ext = item.containerExtension.isEmpty ? "mp4" : item.containerExtension
            let streamURL = URL(string: "\(server.baseURL)/movie/\(server.username)/\(server.password)/\(item.streamID).\(ext)")
            if let idx = vodCats.firstIndex(where: { $0.id == (item.categoryID ?? "") }) {
                vodCats[idx].itemCount += 1
            }
            var movie = VODMovie(
                id: String(item.streamID), name: item.name,
                // resolveURL validates the server-provided image URL (rejects
                // loopback / link-local / private-network hosts that aren't the
                // user's own server) the same way the Dispatcharr path does,
                // closing the SSRF gap where the raw URL(string:) trusted it.
                posterURL: item.streamIcon.flatMap { resolveURL($0, base: server.baseURL) }, backdropURL: nil,
                rating: item.rating ?? "", plot: item.plot ?? "",
                genre: item.genre ?? "", releaseDate: item.releaseDate ?? "",
                duration: "", cast: item.cast ?? "", director: item.director ?? "", imdbID: "",
                categoryID: item.categoryID ?? "", categoryName: catName,
                streamURL: streamURL, containerExtension: ext, serverID: server.id
            )
            // v0.26.0: get_vod_streams now reliably carries the YouTube
            // trailer; surface it. It was decoded into XtreamVODItem but
            // never assigned here, so XC movies never showed a Trailer
            // button (Dispatcharr-native movies already got one).
            movie.youtubeTrailer = item.youtubeTrailer ?? ""
            movie.addedAt = item.added.flatMap(Double.init).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            return movie
        }
        return (movies, vodCats)
    }

    // MARK: - Xtream Codes, Series

    private static func xcSeries(server: ServerSnapshot) async throws -> ([VODSeries], [VODCategory]) {
        let api = XtreamCodesAPI(baseURL: server.baseURL,
                                  username: server.username, password: server.password)
        async let catsTask = api.getSeriesCategories()
        async let seriesTask = api.getSeries()

        let rawCats = (try? await catsTask) ?? []
        let rawSeries = try await seriesTask

        let catMap = Dictionary(uniqueKeysWithValues: rawCats.map { ($0.id, $0.name) })
        var vodCats = rawCats.map { VODCategory(id: $0.id, name: $0.name) }

        let series: [VODSeries] = rawSeries.map { item in
            let catName = catMap[item.categoryID ?? ""] ?? "Uncategorized"
            if let idx = vodCats.firstIndex(where: { $0.id == (item.categoryID ?? "") }) {
                vodCats[idx].itemCount += 1
            }
            return VODSeries(
                id: String(item.seriesID), name: item.name,
                posterURL: item.cover.flatMap { resolveURL($0, base: server.baseURL) }, backdropURL: nil,
                rating: item.rating ?? "", plot: item.plot ?? "",
                genre: item.genre ?? "", releaseDate: item.releaseDate ?? "",
                cast: item.cast ?? "", director: item.director ?? "",
                categoryID: item.categoryID ?? "", categoryName: catName,
                serverID: server.id, seasons: [], episodeCount: 0
            )
        }
        return (series, vodCats)
    }

    private static func xcSeriesDetail(seriesID: String, server: ServerSnapshot) async throws -> VODSeries? {
        let api = XtreamCodesAPI(baseURL: server.baseURL,
                                  username: server.username, password: server.password)
        let detail = try await api.getSeriesInfo(seriesID: seriesID)

        var seasonMap: [Int: [VODEpisode]] = [:]
        for (seasonNumStr, episodes) in (detail.episodes ?? [:]) {
            let seasonNum = Int(seasonNumStr) ?? 0
            for ep in episodes {
                let ext = ep.containerExtension ?? "mp4"
                let urlStr = "\(server.baseURL)/series/\(server.username)/\(server.password)/\(ep.id).\(ext)"
                let vodEp = VODEpisode(
                    id: String(ep.id), seriesID: seriesID,
                    title: ep.title ?? "Episode \(ep.episodeNum ?? 0)",
                    seasonNumber: seasonNum, episodeNumber: ep.episodeNum ?? 0,
                    plot: ep.info?.plot ?? "", duration: ep.info?.duration ?? "",
                    posterURL: ep.info?.movieImage.flatMap { resolveURL($0, base: server.baseURL) },
                    streamURL: URL(string: urlStr),
                    containerExtension: ext, serverID: server.id
                )
                seasonMap[seasonNum, default: []].append(vodEp)
            }
        }

        let seasons: [VODSeason] = seasonMap.map { (num, eps) in
            VODSeason(id: "\(seriesID)-s\(num)", seasonNumber: num,
                      episodes: eps.sorted { $0.episodeNumber < $1.episodeNumber })
        }.sorted { $0.seasonNumber < $1.seasonNumber }

        let info = detail.info
        return VODSeries(
            id: seriesID, name: info?.name ?? "Unknown",
            posterURL: info?.cover.flatMap { resolveURL($0, base: server.baseURL) }, backdropURL: nil,
            rating: info?.rating ?? "", plot: info?.plot ?? "",
            genre: info?.genre ?? "", releaseDate: info?.firstAirDate ?? "",
            cast: info?.cast ?? "", director: info?.director ?? "",
            categoryID: info?.categoryID ?? "", categoryName: "",
            serverID: server.id, seasons: seasons,
            episodeCount: seasons.flatMap(\.episodes).count
        )
    }

    // MARK: - Dispatcharr, Movies

    private static func dispatcharrMovies(server: ServerSnapshot) async throws -> ([VODMovie], [VODCategory]) {
        let api = DispatcharrAPI(baseURL: server.baseURL, auth: .apiKey(server.apiKey), userAgent: server.userAgent, authMode: server.dispatcharrAuthMode)
        let raw = try await api.getVODMovies()
        let base = server.baseURL

        var genreCounts: [String: Int] = [:]
        let movies: [VODMovie] = raw.map { m in
            let streamURL = URL(string: "\(base)/proxy/vod/movie/\(m.uuid)/")
            let genre = m.genre ?? ""
            let catName = genre.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
            let primaryCat = catName.isEmpty ? "Uncategorized" : catName
            // Count all genres for category list
            let allGenres = genre.isEmpty ? ["Uncategorized"] : genre.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for g in allGenres { genreCounts[g, default: 0] += 1 }

            // v1.6.12: surface TMDB-derived metadata that previously
            // got dropped on the floor. `customProperties` is the
            // grab-bag keyed by Dispatcharr's `tasks.py` (cast,
            // director, backdrops, dates). The first usable backdrop
            // path (typically a TMDB CDN slug) becomes the hero
            // image; if the upstream provider only sent a poster, we
            // still get one via the existing `logo` path.
            let cp = m.customProperties
            let backdropPath = cp?.backdropPath?.first(where: { !$0.isEmpty })
            let backdropURL = backdropPath.flatMap { resolveImageURL($0, base: base) }

            var movie = VODMovie(
                id: String(m.id), name: m.title,
                posterURL: m.posterURL.flatMap { resolveURL($0, base: base) },
                backdropURL: backdropURL,
                rating: m.rating ?? "", plot: m.plot ?? "",
                genre: genre,
                releaseDate: bestReleaseDate(custom: cp, year: m.year),
                duration: formatDuration(seconds: m.durationSecs),
                cast: cp?.cast ?? "",
                director: cp?.director ?? "",
                imdbID: m.imdbID ?? "",
                categoryID: primaryCat, categoryName: primaryCat,
                streamURL: streamURL, containerExtension: "mp4", serverID: server.id
            )
            // v1.6.12: TMDB ID is a typed column at list time, so we
            // can wire the "View on TMDB" link before the user even
            // taps into the detail. `youtubeTrailer` and `country`
            // only land via /provider-info/, so list-time leaves them
            // empty (filled later in fetchMovieDetail).
            movie.tmdbID = m.tmdbID ?? ""
            movie.country = cp?.country ?? ""
            movie.dispatcharrUUID = m.uuid
            movie.addedAt = m.createdAt.flatMap(VODService.parseISODate)
            return movie
        }
        let cats = genreCounts.sorted { $0.key < $1.key }.map { VODCategory(id: $0.key, name: $0.key, itemCount: $0.value) }
        return (movies, cats.isEmpty ? [VODCategory(id: "movies", name: "Movies", itemCount: raw.count)] : cats)
    }

    // MARK: - Dispatcharr, Series

    private static func dispatcharrSeries(server: ServerSnapshot) async throws -> ([VODSeries], [VODCategory]) {
        let api = DispatcharrAPI(baseURL: server.baseURL, auth: .apiKey(server.apiKey), userAgent: server.userAgent, authMode: server.dispatcharrAuthMode)
        let raw = try await api.getVODSeries()
        let base = server.baseURL

        var genreCounts: [String: Int] = [:]
        let series: [VODSeries] = raw.map { s in
            let genre = s.genre ?? ""
            let catName = genre.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
            let primaryCat = catName.isEmpty ? "Uncategorized" : catName
            let allGenres = genre.isEmpty ? ["Uncategorized"] : genre.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for g in allGenres { genreCounts[g, default: 0] += 1 }

            // v1.6.12: same TMDB enrichment story as movies, pull
            // backdrop / cast / director / date from custom_properties.
            let cp = s.customProperties
            let backdropPath = cp?.backdropPath?.first(where: { !$0.isEmpty })
            let backdropURL = backdropPath.flatMap { resolveImageURL($0, base: base) }

            var show = VODSeries(
                id: String(s.id), name: s.name,
                posterURL: s.posterURL.flatMap { resolveURL($0, base: base) },
                backdropURL: backdropURL,
                rating: s.rating ?? "", plot: s.plot ?? "",
                genre: genre,
                releaseDate: bestReleaseDate(custom: cp, year: s.year),
                cast: cp?.cast ?? "",
                director: cp?.director ?? "",
                categoryID: primaryCat, categoryName: primaryCat,
                serverID: server.id, seasons: [], episodeCount: 0
            )
            // v1.6.12: surface tmdbID + country at list time so the
            // grid → detail transition can show the "View on TMDB"
            // pill instantly (before the provider-info async fetch
            // returns). `youtubeTrailer` only lands via provider-info
            // for series (typed columns don't carry it).
            show.tmdbID = s.tmdbID ?? ""
            show.country = cp?.country ?? ""
            return show
        }
        let cats = genreCounts.sorted { $0.key < $1.key }.map { VODCategory(id: $0.key, name: $0.key, itemCount: $0.value) }
        return (series, cats.isEmpty ? [VODCategory(id: "shows", name: "TV Shows", itemCount: raw.count)] : cats)
    }

    /// v1.6.12: enrich an existing `VODMovie` with data from
    /// Dispatcharr's `provider-info` action. The list endpoint
    /// (`/api/vod/movies/`) is intentionally slim, `description`,
    /// `genre`, `duration_secs`, and `custom_properties` are all
    /// frequently empty/null even when the admin UI shows full data
    /// for the same movie. The rich data lives behind a per-movie
    /// detail action that lazily refreshes from the upstream Xtream
    /// provider on first call (24h server-side throttle).
    ///
    /// Merge policy: prefer provider-info values when non-empty,
    /// otherwise keep the existing list-time values. This preserves
    /// the immediate render path: VODDetailView shows `item.movie`
    /// instantly, then upgrades when this returns. Network failure
    /// → caller falls back to `existing`, no user-visible regression.
    private static func dispatcharrMovieDetail(existing: VODMovie,
                                                server: ServerSnapshot) async throws -> VODMovie {
        guard let movieID = Int(existing.id) else { return existing }
        let api = DispatcharrAPI(baseURL: server.baseURL, auth: .apiKey(server.apiKey), userAgent: server.userAgent, authMode: server.dispatcharrAuthMode)
        let info = try await api.getMovieProviderInfo(movieID: movieID)
        let base = server.baseURL

        // Backdrop: prefer provider-info's first non-empty backdrop_path
        // entry (TMDB CDN slug), fall back to the list-time backdrop
        // (which would only be set if list-time custom_properties was
        // already populated, rarely true but possible).
        let backdropPath = info.backdropPath?.first(where: { !$0.isEmpty })
        let resolvedBackdrop = backdropPath.flatMap { resolveImageURL($0, base: base) }
        let backdropURL = resolvedBackdrop ?? existing.backdropURL

        // Plot prefers provider-info's `plot` then `description`. The
        // list endpoint's typed `description` column is often empty
        // even for enriched movies; provider-info is canonical.
        let plot: String = {
            if let p = info.plot, !p.isEmpty { return p }
            if let d = info.description, !d.isEmpty { return d }
            return existing.plot
        }()

        // Release date: provider-info `release_date` is the full
        // YYYY-MM-DD string; existing `releaseDate` may be a
        // year-only stringified Int from list-time fallback.
        let releaseDate: String = {
            if let rd = info.releaseDate, !rd.isEmpty { return rd }
            if let y = info.year, y > 0 { return String(y) }
            return existing.releaseDate
        }()

        // Genre: prefer provider-info, fall back to list-time genre
        // (which is the typed column).
        let genre: String = {
            if let g = info.genre, !g.isEmpty { return g }
            return existing.genre
        }()

        // Cast, provider-info uses `actors` (Xtream-style key).
        let cast: String = {
            if let a = info.actors, !a.isEmpty { return a }
            return existing.cast
        }()

        let director: String = {
            if let d = info.director, !d.isEmpty { return d }
            return existing.director
        }()

        let rating: String = {
            if let r = info.rating, !r.isEmpty, r != "0", r != "0.0" { return r }
            return existing.rating
        }()

        let duration = formatDuration(seconds: info.durationSecs ?? 0)
        let displayDuration = duration.isEmpty ? existing.duration : duration
        debugLog("[VOD-Movie] runtime id=\(existing.id) list=\"\(existing.duration)\" info_secs=\(info.durationSecs.map(String.init) ?? "nil") shown=\"\(displayDuration)\"")

        let imdbID: String = {
            if let i = info.imdbID, !i.isEmpty { return i }
            return existing.imdbID
        }()

        var enriched = VODMovie(
            id: existing.id,
            name: existing.name,
            posterURL: existing.posterURL,
            backdropURL: backdropURL,
            rating: rating,
            plot: plot,
            genre: genre,
            releaseDate: releaseDate,
            duration: displayDuration,
            cast: cast,
            director: director,
            imdbID: imdbID,
            categoryID: existing.categoryID,
            categoryName: existing.categoryName,
            streamURL: existing.streamURL,
            containerExtension: existing.containerExtension,
            serverID: existing.serverID
        )

        enriched.addedAt = existing.addedAt
        // v1.6.12 external-link payload. `tmdbID` and `country` may
        // already be set on `existing` from the list endpoint; prefer
        // provider-info values when non-empty since /provider-info/
        // is the canonical merge of typed columns + relation blobs.
        // `youtubeTrailer` only lands here, it's not part of the
        // list shape.
        enriched.tmdbID = {
            if let id = info.tmdbID, !id.isEmpty { return id }
            return existing.tmdbID
        }()
        enriched.youtubeTrailer = {
            if let t = info.youtubeTrailer, !t.isEmpty { return t }
            return existing.youtubeTrailer
        }()
        enriched.country = {
            if let c = info.country, !c.isEmpty { return c }
            return existing.country
        }()
        // Carry the Dispatcharr uuid through enrichment - VODDetailView's
        // version switcher rebuilds the proxy URL from it.
        enriched.dispatcharrUUID = existing.dispatcharrUUID
        return enriched
    }

    /// v1.6.12: series detail now mirrors the movie path, fetch
    /// `/provider-info/` for rich metadata, fetch episodes, merge
    /// everything onto the list-time `existing` series so empty
    /// fields don't blow away values we already had.
    ///
    /// Pre-v1.6.12 this method returned a `VODSeries` with literally
    /// empty strings for every metadata field, on the assumption
    /// that the UI would `??`-fall-back to `item.series`. That was
    /// wrong, `VODDetailView` reads `fullSeries?.cast`, which
    /// returned the empty string (not nil), short-circuiting the
    /// `??` chain. The new approach explicitly merges the
    /// provider-info payload onto `existing`, then attaches
    /// episodes, returning a fully-populated series.
    ///
    /// `existing` is the slim list-time `VODSeries` from
    /// `VODDisplayItem.series`. `nil` is tolerated for legacy
    /// callers but produces a series with empty strings for
    /// every field provider-info doesn't supply.
    ///
    /// **Latency note:** the same first-call provider-info
    /// throttle as movies, first call against a cold series can
    /// take several seconds while Dispatcharr fetches metadata
    /// from the upstream Xtream provider, then 24h cached.
    private static func dispatcharrSeriesDetail(seriesID: String,
                                                server: ServerSnapshot,
                                                existing: VODSeries?) async throws -> VODSeries? {
        let api = DispatcharrAPI(baseURL: server.baseURL, auth: .apiKey(server.apiKey), userAgent: server.userAgent, authMode: server.dispatcharrAuthMode)
        guard let sid = Int(seriesID) else { return nil }
        let base = server.baseURL

        // v1.6.16.x: provider-info FIRST, episodes SECOND.
        //
        // Pre-1.6.16.x ran these concurrently with `async let`,
        // worked fine for series whose episodes were already
        // cached server-side, but for series Dispatcharr hadn't
        // scraped yet (Spiral, Theodosia, Adults), the episodes
        // call returned `[]` because it raced the scrape.
        //
        // The OpenAPI schema is explicit about why: `/api/vod/
        // series/{id}/provider-info/` is described as "Get
        // detailed series information, refreshing from provider
        // if needed", that's the lazy-scrape trigger. Without
        // calling it first, the episodes endpoint returns an
        // empty array because Dispatcharr's per-series episode
        // table hasn't been populated from the upstream Xtream
        // provider yet.
        //
        // Sequential cost: ~one extra network round-trip per
        // first-open of an unscraped series. Acceptable. Already-
        // scraped series still complete in the same total time
        // because both endpoints hit the warm cache fast.
        // Subsequent opens use `SeriesDetailCache` so the cost is
        // paid once.
        let info: DispatcharrVODSeriesProviderInfo?
        do {
            info = try await api.getSeriesProviderInfo(seriesID: sid)
        } catch {
            info = nil
        }
        var episodes = try await api.getVODSeriesEpisodes(seriesID: sid)
        // The dedicated listing can come back empty while provider-info
        // already carries the seasons (PR 92, OverSoft); use those then.
        if episodes.isEmpty, let embedded = info?.episodes, !embedded.isEmpty {
            episodes = embedded
        }

        // Build season map from episodes. v1.6.12 also surfaces
        // episode runtime via `duration_secs` (was always blank
        // pre-1.6.12 because the typed column wasn't decoded).
        var seasonMap: [Int: [VODEpisode]] = [:]
        for ep in episodes {
            let season = ep.seasonNumber ?? 1
            // v1.6.16.x: surface per-episode artwork from
            // `custom_properties.movie_image`. Dispatcharr stores
            // the TMDB still URL there for each episode (typically
            // a w185 path on `image.tmdb.org`). Pre-1.6.16.x we
            // hardcoded `posterURL: nil` because the field was
            // unreliable, but that was an artifact of the
            // concurrent-fetch race causing `episodes` to return
            // empty arrays. Now that provider-info runs first and
            // primes the per-episode cache, `movie_image` is
            // populated and we can render real episode thumbnails
            // in the row instead of a blank placeholder.
            // v1.6.16.x: episode poster with series-poster fallback.
            // Some series (e.g. Kroll Show on the test server)
            // have `custom_properties: null` on every episode,
            // Dispatcharr's TMDB scraper hasn't fetched per-episode
            // stills for that title, even though the series-level
            // metadata is fully populated. Pre-fallback the episode
            // rows rendered as a stack of identical empty
            // rectangles, which read as "AerioTV is broken." Now
            // the rows fall back to the series poster (already on
            // hand from `existing`), so a sparse-metadata series
            // shows a uniform poster across every episode row
            // instead of blanks. Empty-string `movieImage` is
            // treated as missing (`URL(string: "")` returns nil
            // anyway, but the explicit non-empty check is more
            // defensive).
            let episodePoster: URL? = {
                // Route through resolveImageURL (same as the backdrops below)
                // so a TMDB path is rewritten and an absolute URL is validated
                // against the SSRF guard, instead of trusting raw URL(string:).
                if let img = ep.customProperties?.movieImage,
                   !img.isEmpty,
                   let url = resolveImageURL(img, base: base) {
                    return url
                }
                return existing?.posterURL
            }()
            // v1.6.16.x: per-episode rich metadata. Now that the
            // provider-info-first ordering populates the per-episode
            // table, the schema fields (`air_date`, `rating`,
            // `tmdb_id`, `imdb_id`) and `custom_properties.crew`
            // are reliably set, so we plumb them through to the
            // display model. Fields default to "" when absent so
            // the row UI's existing empty-skip logic just works.
            var vodEp = VODEpisode(
                id: String(ep.id), seriesID: seriesID,
                title: ep.title,
                seasonNumber: season, episodeNumber: ep.episodeNumber ?? 0,
                plot: ep.plot ?? "",
                duration: formatDuration(seconds: ep.durationSecs),
                posterURL: episodePoster,
                streamURL: api.proxyEpisodeURL(uuid: ep.uuid,
                                                  preferredStreamID: ep.streams?.first?.streamID),
                containerExtension: "mp4", serverID: server.id
            )
            vodEp.airDate = ep.airDate ?? ""
            vodEp.rating  = ep.rating ?? ""
            vodEp.tmdbID  = ep.tmdbID ?? ""
            vodEp.imdbID  = ep.imdbID ?? ""
            vodEp.crew    = ep.customProperties?.crew ?? ""
            vodEp.dispatcharrUUID = ep.uuid
            seasonMap[season, default: []].append(vodEp)
        }
        let seasons: [VODSeason] = seasonMap.map { (num, eps) in
            VODSeason(id: "\(seriesID)-s\(num)", seasonNumber: num,
                      episodes: eps.sorted { $0.episodeNumber < $1.episodeNumber })
        }.sorted { $0.seasonNumber < $1.seasonNumber }

        // Merge metadata: provider-info wins where non-empty, else
        // fall back to `existing`'s list-time values.
        let cp = info?.customProperties

        let mergedName: String = {
            if let n = info?.name, !n.isEmpty { return n }
            return existing?.name ?? ""
        }()

        let mergedPlot: String = {
            if let d = info?.description, !d.isEmpty { return d }
            return existing?.plot ?? ""
        }()

        let mergedGenre: String = {
            if let g = info?.genre, !g.isEmpty { return g }
            return existing?.genre ?? ""
        }()

        let mergedRating: String = {
            if let r = info?.rating, !r.isEmpty, r != "0", r != "0.0" { return r }
            return existing?.rating ?? ""
        }()

        let mergedReleaseDate: String = {
            // Provider-info doesn't expose a top-level release date
            // for series; try custom_properties first (where
            // `releaseDate` / `first_air_date` may live), then year.
            if let d = cp?.releaseDate, !d.isEmpty { return d }
            if let d = cp?.firstAirDate, !d.isEmpty { return d }
            if let y = info?.year, y > 0 { return String(y) }
            return existing?.releaseDate ?? ""
        }()

        let mergedCast: String = {
            if let c = cp?.cast, !c.isEmpty { return c }
            return existing?.cast ?? ""
        }()

        let mergedDirector: String = {
            if let d = cp?.director, !d.isEmpty { return d }
            return existing?.director ?? ""
        }()

        let mergedCountry: String = {
            if let c = cp?.country, !c.isEmpty { return c }
            return existing?.country ?? ""
        }()

        let mergedTmdbID: String = {
            if let id = info?.tmdbID, !id.isEmpty { return id }
            return existing?.tmdbID ?? ""
        }()

        let mergedYoutubeTrailer: String = {
            if let t = cp?.youtubeTrailer, !t.isEmpty { return t }
            if let t = cp?.trailer, !t.isEmpty { return t }
            return existing?.youtubeTrailer ?? ""
        }()

        // Backdrop: prefer provider-info first non-empty backdrop_path
        // (resolved through TMDB CDN if it's a bare slug), else
        // fall back to existing's list-time backdrop.
        let backdropPath = cp?.backdropPath?.first(where: { !$0.isEmpty })
        let mergedBackdropURL: URL? = backdropPath.flatMap { resolveImageURL($0, base: base) }
            ?? existing?.backdropURL

        // Poster: use the provider-info `cover.url` if present (it's
        // the same TMDB CDN poster the list endpoint exposes via
        // `logo.url`), else keep existing's poster URL.
        let mergedPosterURL: URL? = {
            if let raw = info?.cover?.url, !raw.isEmpty,
               let url = resolveURL(raw, base: base) {
                return url
            }
            return existing?.posterURL
        }()

        var enriched = VODSeries(
            id: seriesID,
            name: mergedName,
            posterURL: mergedPosterURL,
            backdropURL: mergedBackdropURL,
            rating: mergedRating,
            plot: mergedPlot,
            genre: mergedGenre,
            releaseDate: mergedReleaseDate,
            cast: mergedCast,
            director: mergedDirector,
            categoryID: existing?.categoryID ?? "",
            categoryName: existing?.categoryName ?? "",
            serverID: server.id,
            seasons: seasons,
            episodeCount: episodes.count
        )
        enriched.tmdbID = mergedTmdbID
        enriched.youtubeTrailer = mergedYoutubeTrailer
        enriched.country = mergedCountry
        return enriched
    }
}

// MARK: - TMDB program-poster config

/// Opt-in TMDB program-poster settings. OFF by default. The user
/// supplies their own free TMDB v3 API key (Settings > App Behaviors).
/// The key lives in the iCloud Keychain (synchronizable) so it follows
/// the user to their other devices, never in UserDefaults or git. With
/// Dispatcharr Sync on it also syncs per Dispatcharr user (the
/// `tmdbKey` category, docs/DispatcharrSyncSchema.md section 4.13), the
/// one secret that sync carries. When disabled or unkeyed, the whole
/// TMDB path is inert and only server-provided posters show.
enum TMDBPosters {
    /// `@AppStorage` / UserDefaults key for the enable toggle. Synced
    /// across devices via `SyncManager.syncBoolKeys` so it follows the API
    /// key (which syncs through the iCloud Keychain); a reinstall no longer
    /// drops the toggle back to off.
    static let enabledDefaultsKey = "programPostersTMDBEnabled"
    /// Keychain item key for the user's TMDB API key.
    static let keychainKey = "tmdbAPIKey"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledDefaultsKey)
    }

    /// The stored API key, or nil if absent/empty.
    static var apiKey: String? {
        let k = loadAPIKey()
        return k.isEmpty ? nil : k
    }

    /// Read the key, preferring the iCloud-synced copy and falling back
    /// to any legacy local-only copy.
    static func loadAPIKey() -> String {
        if let synced = KeychainHelper.load(key: keychainKey, synchronizable: true),
           !synced.isEmpty { return synced }
        return KeychainHelper.load(key: keychainKey, synchronizable: false) ?? ""
    }

    /// Persist (or clear) the key in the iCloud Keychain so it syncs
    /// across the user's devices; any stale local-only copy is removed
    /// so the synced one is authoritative. `notify` posts
    /// `.tmdbAPIKeyDidChange` so Dispatcharr Sync sends the edit (the
    /// Keychain raises no UserDefaults change); its own apply of a pulled
    /// key passes false.
    /// When the key was last set or cleared on this device (Unix seconds;
    /// absent = unknown), for Dispatcharr Sync's newest-edit-wins rule.
    /// A time, never the key.
    static let editedAtDefaultsKey = "tmdbAPIKeyEditedAt"

    static func saveAPIKey(_ key: String, notify: Bool = true) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        KeychainHelper.delete(keychainKey, synchronizable: false)
        if trimmed.isEmpty {
            KeychainHelper.delete(keychainKey, synchronizable: true)
        } else {
            KeychainHelper.save(trimmed, for: keychainKey, synchronizable: true)
        }
        if notify {
            UserDefaults.standard.set(Int(Date().timeIntervalSince1970), forKey: editedAtDefaultsKey)
            NotificationCenter.default.post(name: .tmdbAPIKeyDidChange, object: nil)
        }
    }
}

extension Notification.Name {
    /// The user saved or cleared the TMDB key on this device.
    static let tmdbAPIKeyDidChange = Notification.Name("aerio.tmdbAPIKeyDidChange")
}

// MARK: - TMDB client (poster-by-title + key validation)

/// Minimal TMDB v3 client used only to (a) validate the user's API key
/// and (b) look up a poster image for a program title. Public CDN
/// images, no auth beyond the user's own key. Results are cached by
/// title so opening several program-info popups doesn't re-query.
enum TMDBService {
    private static let apiBase = "https://api.themoviedb.org/3"
    private static let imageBase = "https://image.tmdb.org/t/p"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        // A v4 token rides as Authorization: Bearer; the guard keeps it on
        // TMDB's host if a response ever redirects (RedirectAuthPolicy).
        return URLSession(configuration: config, delegate: RedirectAuthGuard.shared, delegateQueue: nil)
    }()

    /// title (lowercased) -> poster path ("" = confirmed no-poster miss,
    /// so we don't re-query a title TMDB has nothing for). NSCache is
    /// internally thread-safe, so the global is safe to share.
    nonisolated(unsafe) private static let cache = NSCache<NSString, NSString>()

    private struct SearchResponse: Decodable {
        let results: [Item]
        struct Item: Decodable {
            let posterPath: String?
            let backdropPath: String?
            let mediaType: String?
            let popularity: Double?
            let releaseDate: String?
            let firstAirDate: String?
            enum CodingKeys: String, CodingKey {
                case posterPath = "poster_path"
                case backdropPath = "backdrop_path"
                case mediaType = "media_type"
                case popularity
                case releaseDate = "release_date"
                case firstAirDate = "first_air_date"
            }
        }
    }

    /// TMDB accepts two credential shapes: the classic v3 API Key (sent
    /// as an `api_key` query param) and the newer v4 "Read Access Token",
    /// a JWT sent as an `Authorization: Bearer` header. The user may
    /// paste either (TMDB's settings page shows the token first), so we
    /// detect the JWT shape and route auth accordingly - otherwise a
    /// pasted v4 token would silently 401 as an api_key param.
    private static func isBearerToken(_ key: String) -> Bool {
        key.hasPrefix("eyJ") && key.filter { $0 == "." }.count == 2
    }

    /// Build an authorized GET request for `path`, attaching the user's
    /// credential as either a bearer header (v4 token) or an api_key
    /// query item (v3 key).
    private static func makeRequest(path: String, queryItems: [URLQueryItem] = [], key: String) -> URLRequest? {
        guard var comps = URLComponents(string: apiBase + path) else { return nil }
        let bearer = isBearerToken(key)
        var items = queryItems
        if !bearer { items.append(URLQueryItem(name: "api_key", value: key)) }
        comps.queryItems = items.isEmpty ? nil : items
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        if bearer { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// Validate a credential by hitting `/configuration`. 200 = valid.
    static func validateKey(_ key: String) async -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let req = makeRequest(path: "/configuration", key: trimmed) else { return false }
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// Look up a poster image URL for a program title via
    /// `/search/multi`. Returns an `image.tmdb.org` CDN URL or nil.
    /// `include_adult=false` per the app's fail-closed content policy.
    static func posterURL(forTitle title: String, apiKey: String, size: String = "w500") async -> URL? {
        let cacheKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cacheKey.isEmpty else { return nil }
        if let cached = cache.object(forKey: cacheKey as NSString) {
            let path = cached as String
            return path.isEmpty ? nil : URL(string: imageBase + "/\(size)" + path)
        }
        // Android-parity sanitation: split the trailing "(YYYY)" off the
        // query text (a year embedded in the query reliably misses on
        // /search/multi) and retry once with leading punctuation stripped.
        // /search/multi has no year parameter, so the year is re-applied to
        // the RESULTS as a preference tier, not a hard filter; a playlist
        // year disagreeing with TMDB still finds art.
        let (cleaned, year) = splitTitleYear(title)
        guard !cleaned.isEmpty else { return nil }
        var path: String?
        var sawResponse = false
        for attempt in searchAttempts(for: cleaned) {
            guard let req = makeRequest(path: "/search/multi", queryItems: [
                URLQueryItem(name: "query", value: attempt),
                URLQueryItem(name: "include_adult", value: "false")
            ], key: apiKey) else { continue }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(SearchResponse.self, from: data)
            else { continue } // transport failure / non-200: never cached
            sawResponse = true
            let typedHits = decoded.results.filter {
                ($0.posterPath?.isEmpty == false) && ($0.mediaType == "movie" || $0.mediaType == "tv")
            }
            if let y = year,
               let hit = typedHits.first(where: { ($0.releaseDate ?? $0.firstAirDate ?? "").hasPrefix(y) }) {
                path = hit.posterPath
            } else if let hit = typedHits.first {
                path = hit.posterPath
            } else if let any = decoded.results.first(where: { $0.posterPath?.isEmpty == false }) {
                path = any.posterPath
            }
            if path != nil { break }
        }
        // Cache "" only when TMDB actually answered (confirmed miss);
        // keep transport failures retryable.
        if sawResponse {
            cache.setObject((path ?? "") as NSString, forKey: cacheKey as NSString)
        }
        let posterURL = (path?.isEmpty == false) ? URL(string: imageBase + "/\(size)" + path!) : nil
        // Verification breadcrumb: proves TMDB was queried and shows what
        // came back (the API key is never logged). Logs misses too, unlike
        // the ProgramInfo-only hit log, and this also covers the VOD path.
        debugLog("🎬 TMDB search '\(title)' -> \(posterURL?.absoluteString ?? "no match")")
        return posterURL
    }

    nonisolated(unsafe) private static let backdropCache = NSCache<NSString, NSString>()

    /// Landscape art for a VOD item, Android parity (OnDemandViewModel
    /// heroBackdropUrl): the item's exact tmdb_id first, so the hero shows
    /// the same title the details page loads, then a year-aware title search.
    static func backdropURL(for item: VODDisplayItem, apiKey: String, size: String = "w1280") async -> URL? {
        let isMovie = item.type != .series
        let id = (item.movie?.tmdbID ?? item.series?.tmdbID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty, let d = await details(forTMDBID: id, isMovie: isMovie, apiKey: apiKey) {
            return d.backdropPath.flatMap { imageURL(path: $0, size: size) }
        }
        return await backdropURL(forTitle: item.tmdbSearchTitle, isMovie: isMovie, apiKey: apiKey, size: size)
    }

    /// Landscape art for a title (hero fallback when the provider row has
    /// none): /search/multi, year-preferred, w1280. Cached per title.
    static func backdropURL(forTitle title: String, isMovie: Bool, apiKey: String, size: String = "w1280") async -> URL? {
        let cacheKey = "\(isMovie ? "m" : "t"):" + title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let cached = backdropCache.object(forKey: cacheKey as NSString) {
            let path = cached as String
            return path.isEmpty ? nil : URL(string: imageBase + "/\(size)" + path)
        }
        let (cleaned, year) = splitTitleYear(title)
        guard !cleaned.isEmpty else { return nil }
        let wantType = isMovie ? "movie" : "tv"
        var path: String?
        var sawResponse = false
        for attempt in searchAttempts(for: cleaned) {
            guard let req = makeRequest(path: "/search/multi", queryItems: [
                URLQueryItem(name: "query", value: attempt),
                URLQueryItem(name: "include_adult", value: "false")
            ], key: apiKey) else { continue }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(SearchResponse.self, from: data)
            else { continue }
            sawResponse = true
            let hits = decoded.results.filter { ($0.backdropPath?.isEmpty == false) && $0.mediaType == wantType }
            if let y = year, let hit = hits.first(where: { ($0.releaseDate ?? $0.firstAirDate ?? "").hasPrefix(y) }) {
                path = hit.backdropPath
            } else if let hit = hits.first {
                path = hit.backdropPath
            }
            if path != nil { break }
        }
        if sawResponse { backdropCache.setObject((path ?? "") as NSString, forKey: cacheKey as NSString) }
        return (path?.isEmpty == false) ? URL(string: imageBase + "/\(size)" + path!) : nil
    }

    // MARK: Per-title search (art cache enrichment)

    private struct TitleSearchResponse: Decodable {
        struct Item: Decodable {
            let id: Int?
            let posterPath: String?
            let backdropPath: String?
            let releaseDate: String?
            let firstAirDate: String?
            let popularity: Double?
            let overview: String?
            let voteAverage: Double?
            let genreIds: [Int]?
            enum CodingKeys: String, CodingKey {
                case id, popularity, overview
                case voteAverage = "vote_average"
                case genreIds = "genre_ids"
                case posterPath = "poster_path"
                case backdropPath = "backdrop_path"
                case releaseDate = "release_date"
                case firstAirDate = "first_air_date"
            }
        }
        let results: [Item]?
    }

    /// One typed search (movie or tv) with a year filter when the title
    /// carries one. Returns nil on transport failure (retryable) and an
    /// entry with empty paths on a confirmed miss.
    static func lookupArt(title: String, isMovie: Bool, apiKey: String) async -> TMDBArtCache.Entry? {
        let (cleaned, year) = splitTitleYear(title)
        guard !cleaned.isEmpty else { return TMDBArtCache.Entry(tmdbID: "", poster: "", backdrop: "", at: Date(), overview: "") }
        let path = isMovie ? "/search/movie" : "/search/tv"
        var items = [URLQueryItem(name: "query", value: cleaned), URLQueryItem(name: "include_adult", value: "false")]
        if let y = year { items.append(URLQueryItem(name: isMovie ? "year" : "first_air_date_year", value: y)) }
        guard let req = makeRequest(path: path, queryItems: items, key: apiKey) else { return nil }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        if http.statusCode == 429 { return nil }
        guard http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(TitleSearchResponse.self, from: data) else { return nil }
        let results = decoded.results ?? []
        let hit = results.first(where: { $0.posterPath?.isEmpty == false })
            ?? results.first
        let date = (isMovie ? hit?.releaseDate : hit?.firstAirDate) ?? ""
        let vote = hit?.voteAverage ?? 0
        let genres = (hit?.genreIds ?? []).compactMap { genreNames[$0] }
        return TMDBArtCache.Entry(tmdbID: hit?.id.map(String.init) ?? "",
                                  poster: hit?.posterPath ?? "", backdrop: hit?.backdropPath ?? "",
                                  at: Date(), overview: hit?.overview ?? "",
                                  year: date.count >= 4 ? String(date.prefix(4)) : "",
                                  rating: vote > 0 ? String(format: "%.1f", vote) : "",
                                  genres: genres.joined(separator: ", "))
    }

    /// TMDB's fixed genre ids (movie and tv lists combined) for the search
    /// rows, which carry ids only.
    static let genreNames: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime",
        99: "Documentary", 18: "Drama", 10751: "Family", 14: "Fantasy", 36: "History",
        27: "Horror", 10402: "Music", 9648: "Mystery", 10749: "Romance",
        878: "Science Fiction", 10770: "TV Movie", 53: "Thriller", 10752: "War",
        37: "Western", 10759: "Action & Adventure", 10762: "Kids", 10763: "News",
        10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap", 10767: "Talk",
        10768: "War & Politics",
    ]

    static func imageURL(path: String, size: String) -> URL? {
        path.isEmpty ? nil : URL(string: imageBase + "/\(size)" + path)
    }

    private struct DetailResponse: Decodable {
        let posterPath: String?
        enum CodingKeys: String, CodingKey { case posterPath = "poster_path" }
    }

    /// Poster by exact TMDB id (no fuzzy matching) - used for VOD items
    /// that already carry a tmdb_id. `isMovie` picks /movie vs /tv.
    static func posterURL(forTMDBID id: String, isMovie: Bool, apiKey: String, size: String = "w500") async -> URL? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cacheKey = "id:\(isMovie ? "movie" : "tv"):\(trimmed)"
        if let cached = cache.object(forKey: cacheKey as NSString) {
            let path = cached as String
            return path.isEmpty ? nil : URL(string: imageBase + "/\(size)" + path)
        }
        guard let req = makeRequest(path: "/\(isMovie ? "movie" : "tv")/\(trimmed)", key: apiKey) else { return nil }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(DetailResponse.self, from: data)
        else { return nil }
        cache.setObject((decoded.posterPath ?? "") as NSString, forKey: cacheKey as NSString)
        let posterURL = (decoded.posterPath?.isEmpty == false) ? URL(string: imageBase + "/\(size)" + decoded.posterPath!) : nil
        debugLog("🎬 TMDB id \(trimmed) (\(isMovie ? "movie" : "tv")) -> \(posterURL?.absoluteString ?? "no match")")
        return posterURL
    }
}

// MARK: - TMDB rich data models (Android parity: TMDBService.kt)

/// Display-ready detail fields backfilled from TMDB when the server and
/// provider-info leave them blank. Every field optional; blank strings are
/// stripped to nil at parse.
struct TMDBDetails: Sendable {
    let overview: String?
    let genres: String?
    let castTop: String?
    let director: String?
    let year: String?
    let voteAverage: String?
    let posterPath: String?
    var backdropPath: String? = nil
    /// Minutes (movie runtime, or the first episode_run_time for tv).
    var runtimeMinutes: Int? = nil
}

/// One cast or crew member. `id` stays a String even though TMDB sends an
/// Int, because every consumer round-trips it into the /person/{id} path.
/// `role` is the character name for cast, "Director"/"Creator" for crew.
struct TMDBPerson: Identifiable, Sendable {
    let id: String
    let name: String
    let role: String?
    let profilePath: String?
}

struct TMDBCredits: Sendable {
    let cast: [TMDBPerson]
    let directors: [TMDBPerson]
}

/// A Known For tile. `posterPath` is required (entries without art are
/// filtered before display); `isMovie` routes the deep-link.
struct TMDBKnownForItem: Identifiable, Sendable {
    let id: String
    let title: String
    let posterPath: String
    let isMovie: Bool
}

struct TMDBPersonBio: Sendable {
    let name: String
    let biography: String?
    let birthday: String?
    let deathday: String?
    let placeOfBirth: String?
    let profilePath: String?
    let knownFor: [TMDBKnownForItem]
}

// MARK: - TMDB rich data endpoints (details / credits / person bio)

extension TMDBService {

    /// TMDB ids arrive as JSON Ints but some proxies stringify them;
    /// decode either shape and keep the String (it round-trips into URL
    /// paths).
    private struct FlexID: Decodable {
        let value: String?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let i = try? c.decode(Int.self) { value = String(i) }
            else if let s = try? c.decode(String.self) { value = s.isEmpty ? nil : s }
            else { value = nil }
        }
    }

    /// Int-or-String tolerant integer (episode_count / order).
    private struct FlexInt: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let i = try? c.decode(Int.self) { value = i }
            else if let s = try? c.decode(String.self) { value = Int(s) }
            else { value = nil }
        }
    }

    private struct DetailsCreditsResponse: Decodable {
        let overview: String?
        let genres: [Genre]?
        let releaseDate: String?
        let firstAirDate: String?
        let voteAverage: Double?
        let posterPath: String?
        let backdropPath: String?
        let runtime: Int?
        let episodeRunTime: [Int]?
        let createdBy: [CreatedBy]?
        let credits: CreditsBlock?
        struct Genre: Decodable { let name: String? }
        struct CreatedBy: Decodable {
            let id: FlexID?
            let name: String?
            let profilePath: String?
            enum CodingKeys: String, CodingKey {
                case id, name
                case profilePath = "profile_path"
            }
        }
        struct CreditsBlock: Decodable {
            let cast: [CastEntry]?
            let crew: [CrewEntry]?
        }
        struct CastEntry: Decodable {
            let id: FlexID?
            let name: String?
            let character: String?
            let profilePath: String?
            enum CodingKeys: String, CodingKey {
                case id, name, character
                case profilePath = "profile_path"
            }
        }
        struct CrewEntry: Decodable {
            let id: FlexID?
            let name: String?
            let job: String?
            let profilePath: String?
            enum CodingKeys: String, CodingKey {
                case id, name, job
                case profilePath = "profile_path"
            }
        }
        enum CodingKeys: String, CodingKey {
            case overview, genres, credits
            case releaseDate = "release_date"
            case firstAirDate = "first_air_date"
            case voteAverage = "vote_average"
            case posterPath = "poster_path"
            case backdropPath = "backdrop_path"
            case runtime
            case episodeRunTime = "episode_run_time"
            case createdBy = "created_by"
        }
    }

    private struct PersonResponse: Decodable {
        let name: String?
        let biography: String?
        let birthday: String?
        let deathday: String?
        let placeOfBirth: String?
        let profilePath: String?
        let combinedCredits: CombinedCredits?
        struct CombinedCredits: Decodable { let cast: [Entry]? }
        struct Entry: Decodable {
            let id: FlexID?
            let title: String?
            let name: String?
            let posterPath: String?
            let mediaType: String?
            let genreIds: [Int]?
            let character: String?
            let episodeCount: FlexInt?
            let order: FlexInt?
            let popularity: Double?
            enum CodingKeys: String, CodingKey {
                case id, title, name, character, order, popularity
                case posterPath = "poster_path"
                case mediaType = "media_type"
                case genreIds = "genre_ids"
                case episodeCount = "episode_count"
            }
        }
        enum CodingKeys: String, CodingKey {
            case name, biography, birthday, deathday
            case placeOfBirth = "place_of_birth"
            case profilePath = "profile_path"
            case combinedCredits = "combined_credits"
        }
    }

    private struct TypedSearchResponse: Decodable {
        let results: [Entry]?
        struct Entry: Decodable { let id: FlexID? }
    }

    /// NSCache stores classes; tiny box for the struct payloads. All four
    /// rich caches are success-only (a transport failure or non-200 is
    /// never cached so it stays retryable; see the dossier gotcha about a
    /// bad-key period poisoning titles forever).
    private final class Box<T>: NSObject {
        let value: T
        init(_ value: T) { self.value = value }
    }

    nonisolated(unsafe) private static let detailsCache = NSCache<NSString, Box<TMDBDetails>>()
    nonisolated(unsafe) private static let creditsCache = NSCache<NSString, Box<TMDBCredits>>()
    nonisolated(unsafe) private static let personBioCache = NSCache<NSString, Box<TMDBPersonBio>>()

    /// Drop ALL caches. Called when the user saves a new API key: misses
    /// cached under the previous key (e.g. while a bad key 401ed) must not
    /// survive a key change; positives re-resolve cheaply on next lookup.
    static func clearCache() {
        cache.removeAllObjects()
        detailsCache.removeAllObjects()
        creditsCache.removeAllObjects()
        personBioCache.removeAllObjects()
    }

    /// Shared blank-stripping helper.
    private static func nonBlank(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    // MARK: Title sanitation (typed search)

    /// Trailing "(YYYY)" where YYYY is 19xx/20xx.
    private static let trailingYearRegex =
        try! NSRegularExpression(pattern: #"\(((?:19|20)\d{2})\)\s*$"#)

    /// Split a trailing year off a playlist title. A name that is ONLY
    /// "(2010)" keeps its original text with year nil rather than sending
    /// an empty query.
    static func splitTitleYear(_ raw: String) -> (title: String, year: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let m = trailingYearRegex.firstMatch(in: trimmed, range: range),
              let whole = Range(m.range, in: trimmed),
              let yearRange = Range(m.range(at: 1), in: trimmed) else {
            return (trimmed, nil)
        }
        let cleaned = String(trimmed[..<whole.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return (trimmed, nil) }
        return (cleaned, String(trimmed[yearRange]))
    }

    /// Query attempts in order: the cleaned title, then the title with
    /// leading non-alphanumerics stripped (TMDB search trips on a leading
    /// "#" etc.), filtered non-empty and deduplicated.
    private static func searchAttempts(for cleaned: String) -> [String] {
        var attempts = [cleaned]
        let stripped = String(cleaned.drop { !$0.isLetter && !$0.isNumber })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty { attempts.append(stripped) }
        var seen = Set<String>()
        return attempts.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: Title -> id resolution (typed search, year-aware)

    /// Resolve a TMDB id for a title via the TYPED search endpoint
    /// (/search/movie or /search/tv), which accepts a year filter that
    /// /search/multi lacks. Attempt order: each searchAttempts entry WITH
    /// the year; then, only when a year was actually extracted, one final
    /// no-year attempt (playlist years sometimes disagree with TMDB).
    /// Cached in the shared cache under "details-id:<kind>:<orig lower>";
    /// "" is a confirmed miss. Failed requests are never cached.
    static func resolveID(forTitle title: String, isMovie: Bool, apiKey: String) async -> String? {
        let kind = isMovie ? "movie" : "tv"
        let cacheKey = "details-id:\(kind):\(title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        if let cached = cache.object(forKey: cacheKey as NSString) {
            let s = cached as String
            return s.isEmpty ? nil : s
        }
        let (cleaned, year) = splitTitleYear(title)
        guard !cleaned.isEmpty else { return nil }
        let yearParam = isMovie ? "year" : "first_air_date_year"

        var plans: [(query: String, year: String?)] = searchAttempts(for: cleaned).map { ($0, year) }
        if year != nil { plans.append((cleaned, nil)) }

        var sawConfirmedMiss = false
        for plan in plans {
            var items = [
                URLQueryItem(name: "query", value: plan.query),
                URLQueryItem(name: "include_adult", value: "false")
            ]
            if let y = plan.year { items.append(URLQueryItem(name: yearParam, value: y)) }
            guard let req = makeRequest(path: "/search/\(kind)", queryItems: items, key: apiKey) else { continue }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(TypedSearchResponse.self, from: data) else {
                // Transport failure / non-200: never cache, stays retryable.
                continue
            }
            sawConfirmedMiss = true
            if let id = decoded.results?.first?.id?.value, !id.isEmpty {
                cache.setObject(id as NSString, forKey: cacheKey as NSString)
                debugLog("🎬 TMDB resolve '\(title)' (\(kind)) -> id \(id)")
                return id
            }
        }
        if sawConfirmedMiss {
            cache.setObject("" as NSString, forKey: cacheKey as NSString)
            debugLog("🎬 TMDB resolve '\(title)' (\(kind)) -> no match")
        }
        return nil
    }

    // MARK: Details (metadata backfill)

    /// Detail fields by exact TMDB id. One request carries details AND
    /// credits via append_to_response; details and credits still cache
    /// independently (the second hit is cheap, mirrors Android).
    static func details(forTMDBID id: String, isMovie: Bool, apiKey: String) async -> TMDBDetails? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let kind = isMovie ? "movie" : "tv"
        let cacheKey = "details:\(kind):\(trimmed)" as NSString
        if let boxed = detailsCache.object(forKey: cacheKey) { return boxed.value }
        guard let req = makeRequest(path: "/\(kind)/\(trimmed)",
                                    queryItems: [URLQueryItem(name: "append_to_response", value: "credits")],
                                    key: apiKey) else { return nil }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(DetailsCreditsResponse.self, from: data)
        else { return nil }

        let genres = decoded.genres?.compactMap { nonBlank($0.name) }.joined(separator: ", ")
        // Filter THEN cap: an invalid row among the first 6 should backfill
        // from later entries instead of shrinking the list.
        let castTop = decoded.credits?.cast?.compactMap { nonBlank($0.name) }.prefix(6).joined(separator: ", ")
        let director: String?
        if isMovie {
            director = decoded.credits?.crew?
                .filter { $0.job == "Director" }
                .compactMap { nonBlank($0.name) }
                .joined(separator: ", ")
        } else {
            director = decoded.createdBy?.compactMap { nonBlank($0.name) }.joined(separator: ", ")
        }
        let dateStr = isMovie ? decoded.releaseDate : decoded.firstAirDate
        let year = nonBlank(dateStr).map { String($0.prefix(4)) }
        // vote_average 0.0 means unrated on TMDB; drop it.
        let vote: String? = (decoded.voteAverage ?? 0) > 0 ? String(format: "%.1f", decoded.voteAverage!) : nil

        let details = TMDBDetails(
            overview: nonBlank(decoded.overview),
            genres: nonBlank(genres),
            castTop: nonBlank(castTop),
            director: nonBlank(director),
            year: year,
            voteAverage: vote,
            posterPath: nonBlank(decoded.posterPath),
            backdropPath: nonBlank(decoded.backdropPath),
            runtimeMinutes: (decoded.runtime ?? decoded.episodeRunTime?.first).flatMap { $0 > 0 ? $0 : nil }
        )
        detailsCache.setObject(Box(details), forKey: cacheKey)
        debugLog("🎬 TMDB details id \(trimmed) (\(kind)) -> ok")
        return details
    }

    static func details(forTitle title: String, isMovie: Bool, apiKey: String) async -> TMDBDetails? {
        guard let id = await resolveID(forTitle: title, isMovie: isMovie, apiKey: apiKey) else { return nil }
        return await details(forTMDBID: id, isMovie: isMovie, apiKey: apiKey)
    }

    // MARK: Structured credits

    private static func parsePerson(id: FlexID?, name: String?, role: String?, profilePath: String?) -> TMDBPerson? {
        // Rows missing a name or id can neither render nor deep-link.
        guard let pid = id?.value, !pid.isEmpty, let n = nonBlank(name) else { return nil }
        return TMDBPerson(id: pid, name: n, role: nonBlank(role), profilePath: nonBlank(profilePath))
    }

    /// Structured cast (first 20) + directors. Movies: crew rows with
    /// job=="Director" (role "Director"). TV: top-level created_by (role
    /// "Creator"); TMDB tv has no per-series Director job.
    static func credits(forTMDBID id: String, isMovie: Bool, apiKey: String) async -> TMDBCredits? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let kind = isMovie ? "movie" : "tv"
        let cacheKey = "credits:\(kind):\(trimmed)" as NSString
        if let boxed = creditsCache.object(forKey: cacheKey) { return boxed.value }
        guard let req = makeRequest(path: "/\(kind)/\(trimmed)",
                                    queryItems: [URLQueryItem(name: "append_to_response", value: "credits")],
                                    key: apiKey) else { return nil }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(DetailsCreditsResponse.self, from: data)
        else { return nil }

        // Filter THEN cap (same rationale as castTop above).
        let cast = (decoded.credits?.cast ?? []).compactMap {
            parsePerson(id: $0.id, name: $0.name, role: $0.character, profilePath: $0.profilePath)
        }.prefix(20)
        let directors: [TMDBPerson]
        if isMovie {
            directors = (decoded.credits?.crew ?? [])
                .filter { $0.job == "Director" }
                .compactMap { parsePerson(id: $0.id, name: $0.name, role: "Director", profilePath: $0.profilePath) }
        } else {
            directors = (decoded.createdBy ?? [])
                .compactMap { parsePerson(id: $0.id, name: $0.name, role: "Creator", profilePath: $0.profilePath) }
        }
        let credits = TMDBCredits(cast: Array(cast), directors: directors)
        creditsCache.setObject(Box(credits), forKey: cacheKey)
        debugLog("🎬 TMDB credits id \(trimmed) (\(kind)) -> cast \(credits.cast.count), directors \(credits.directors.count)")
        return credits
    }

    static func credits(forTitle title: String, isMovie: Bool, apiKey: String) async -> TMDBCredits? {
        guard let id = await resolveID(forTitle: title, isMovie: isMovie, apiKey: apiKey) else { return nil }
        return await credits(forTMDBID: id, isMovie: isMovie, apiKey: apiKey)
    }

    // MARK: People search (Movies tab cast & crew search)

    struct PersonHit: Sendable {
        let id: String
        let name: String
        let popularity: Double
    }

    private struct PersonSearchResponse: Decodable {
        struct Entry: Decodable {
            let id: FlexID?
            let name: String?
            let popularity: Double?
            let knownForDepartment: String?
            enum CodingKeys: String, CodingKey {
                case id, name, popularity
                case knownForDepartment = "known_for_department"
            }
        }
        let results: [Entry]?
    }

    /// People matching a typed name: TMDB's first page, most popular
    /// first, requiring the query to appear in the name (a two-letter
    /// query would otherwise hit random people). The caller tries the top
    /// few and keeps the one with the most films in the library: "boyle"
    /// alone resolved to Peter Boyle (0 in library) over Danny Boyle
    /// (28 Years Later is there), Logan 2026-09-04.
    static func searchPeople(_ query: String, apiKey: String, limit: Int = 5) async -> [PersonHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 3 else { return [] }
        guard let req = makeRequest(path: "/search/person",
                                    queryItems: [URLQueryItem(name: "query", value: q),
                                                 URLQueryItem(name: "include_adult", value: "false")],
                                    key: apiKey) else { return [] }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(PersonSearchResponse.self, from: data)
        else { return [] }
        let needle = q.lowercased()
        return Array((decoded.results ?? []).compactMap { e -> PersonHit? in
            guard let id = e.id?.value, let name = nonBlank(e.name),
                  name.lowercased().contains(needle) else { return nil }
            return PersonHit(id: id, name: name, popularity: e.popularity ?? 0)
        }.sorted { $0.popularity > $1.popularity }.prefix(limit))
    }

    private struct CreditsResponse: Decodable {
        struct Entry: Decodable {
            let id: FlexID?
            let title: String?
            let name: String?
            let posterPath: String?
            enum CodingKeys: String, CodingKey {
                case id, title, name
                case posterPath = "poster_path"
            }
        }
        let cast: [Entry]?
        let crew: [Entry]?
    }

    /// Every film (or show) a person acted in or crewed on, deduped by id.
    /// Poster-less rows are kept: the caller matches against the library,
    /// which supplies its own artwork.
    static func personCredits(personID: String, isMovie: Bool, apiKey: String) async -> [TMDBKnownForItem] {
        let path = isMovie ? "/person/\(personID)/movie_credits" : "/person/\(personID)/tv_credits"
        guard let req = makeRequest(path: path, key: apiKey) else { return [] }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(CreditsResponse.self, from: data)
        else { return [] }
        var seen = Set<String>()
        var out: [TMDBKnownForItem] = []
        for e in (decoded.cast ?? []) + (decoded.crew ?? []) {
            guard let id = e.id?.value, !id.isEmpty, seen.insert(id).inserted,
                  let title = nonBlank(e.title ?? e.name) else { continue }
            out.append(TMDBKnownForItem(id: id, title: title, posterPath: e.posterPath ?? "", isMovie: isMovie))
        }
        return out
    }

    // MARK: Season episodes (series page: titles, stills, per-episode cast)

    struct EpisodeInfo: Sendable {
        let episodeNumber: Int
        let name: String?
        let overview: String?
        let stillPath: String?
        let guestStars: [TMDBPerson]
        let crew: [TMDBPerson]
    }

    private struct SeasonResponse: Decodable {
        struct Episode: Decodable {
            let episodeNumber: Int?
            let name: String?
            let overview: String?
            let stillPath: String?
            let guestStars: [Member]?
            let crew: [Member]?
            struct Member: Decodable {
                let id: FlexID?
                let name: String?
                let character: String?
                let job: String?
                let profilePath: String?
                enum CodingKeys: String, CodingKey {
                    case id, name, character, job
                    case profilePath = "profile_path"
                }
            }
            enum CodingKeys: String, CodingKey {
                case name, overview, crew
                case episodeNumber = "episode_number"
                case stillPath = "still_path"
                case guestStars = "guest_stars"
            }
        }
        let episodes: [Episode]?
    }

    nonisolated(unsafe) private static let seasonCache = NSCache<NSString, Box<[EpisodeInfo]>>()

    /// One request per season: every episode's TMDB name, overview, still
    /// and its guest stars + crew (director / writer first). Cached.
    static func seasonEpisodes(tvID: String, season: Int, apiKey: String) async -> [EpisodeInfo] {
        let key = "season:\(tvID):\(season)" as NSString
        if let boxed = seasonCache.object(forKey: key) { return boxed.value }
        guard let req = makeRequest(path: "/tv/\(tvID)/season/\(season)", key: apiKey) else { return [] }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(SeasonResponse.self, from: data)
        else { return [] }
        let jobOrder = ["Director": 0, "Writer": 1, "Teleplay": 1, "Story": 2]
        let out: [EpisodeInfo] = (decoded.episodes ?? []).compactMap { e in
            guard let n = e.episodeNumber else { return nil }
            let guests = (e.guestStars ?? []).compactMap {
                parsePerson(id: $0.id, name: $0.name, role: $0.character, profilePath: $0.profilePath)
            }
            var seenCrew = Set<String>()
            let crew = (e.crew ?? [])
                .filter { jobOrder[$0.job ?? ""] != nil }
                .sorted { (jobOrder[$0.job ?? ""] ?? 9) < (jobOrder[$1.job ?? ""] ?? 9) }
                .compactMap { parsePerson(id: $0.id, name: $0.name, role: $0.job, profilePath: $0.profilePath) }
                .filter { seenCrew.insert($0.id).inserted }
            return EpisodeInfo(episodeNumber: n, name: nonBlank(e.name), overview: nonBlank(e.overview),
                               stillPath: nonBlank(e.stillPath), guestStars: Array(guests.prefix(12)), crew: crew)
        }
        seasonCache.setObject(Box(out), forKey: key)
        return out
    }

    // MARK: Recommendations (detail page "Related")

    private struct RecommendationsResponse: Decodable {
        struct Entry: Decodable {
            let id: FlexID?
            let title: String?
            let name: String?
            let posterPath: String?
            enum CodingKeys: String, CodingKey {
                case id, title, name
                case posterPath = "poster_path"
            }
        }
        let results: [Entry]?
    }

    /// TMDB's recommendations for a title (pages 1-2, up to 40 rows),
    /// falling back to "similar" when recommendations come back empty
    /// (common for new or niche titles). Poster-less rows are dropped.
    /// The caller narrows to what exists in the user's library, which is
    /// why two pages are worth fetching: an exact-match library hit rate
    /// of ~10-15% left a 20-row list with two or three posters.
    static func recommendations(forTMDBID id: String, isMovie: Bool, apiKey: String) async -> [TMDBKnownForItem] {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let kind = isMovie ? "movie" : "tv"
        for endpoint in ["recommendations", "similar"] {
            var items: [TMDBKnownForItem] = []
            var seen = Set<String>()
            for page in 1...2 {
                guard let req = makeRequest(path: "/\(kind)/\(trimmed)/\(endpoint)",
                                            queryItems: [URLQueryItem(name: "page", value: String(page))],
                                            key: apiKey) else { break }
                guard let (data, resp) = try? await session.data(for: req),
                      let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let decoded = try? JSONDecoder().decode(RecommendationsResponse.self, from: data)
                else { break }
                let rows = decoded.results ?? []
                for e in rows {
                    guard let rid = e.id?.value, !rid.isEmpty, seen.insert(rid).inserted,
                          let title = nonBlank(e.title ?? e.name),
                          let poster = nonBlank(e.posterPath) else { continue }
                    items.append(TMDBKnownForItem(id: rid, title: title, posterPath: poster, isMovie: isMovie))
                }
                // A short first page means there is no second one.
                if rows.count < 20 { break }
            }
            if !items.isEmpty {
                debugLog("🎬 TMDB \(endpoint) id \(trimmed) (\(kind)) -> \(items.count)")
                return items
            }
        }
        return []
    }

    // MARK: Person bio + Known For

    /// Known For cameo filter (mirrors the Android heuristic, which itself
    /// reproduces TMDB's own person-page intent): a row survives only when
    /// it has id+title+poster, is not Talk(10767)/News(10763)/Reality(10764),
    /// is not the person playing themselves, has episode_count >= 3 when
    /// present, order <= 8 when present, and media_type is exactly movie
    /// or tv. Survivors sort by popularity desc, dedupe by id (most
    /// popular duplicate wins), cap 8.
    private static func parseKnownFor(_ entries: [PersonResponse.Entry]?) -> [TMDBKnownForItem] {
        guard let entries else { return [] }
        let excludedGenres: Set<Int> = [10767, 10763, 10764]
        let survivors: [(item: TMDBKnownForItem, popularity: Double)] = entries.compactMap { e in
            guard let id = e.id?.value, !id.isEmpty,
                  let title = nonBlank(e.title ?? e.name),
                  let poster = nonBlank(e.posterPath) else { return nil }
            if let gids = e.genreIds, gids.contains(where: { excludedGenres.contains($0) }) { return nil }
            if let ch = e.character?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                if ch == "self" || ch.hasPrefix("self ") || ch == "herself" || ch == "himself" { return nil }
            }
            if let epCount = e.episodeCount?.value, epCount < 3 { return nil }
            if let order = e.order?.value, order > 8 { return nil }
            guard e.mediaType == "movie" || e.mediaType == "tv" else { return nil }
            return (TMDBKnownForItem(id: id, title: title, posterPath: poster, isMovie: e.mediaType == "movie"),
                    e.popularity ?? 0)
        }
        var seen = Set<String>()
        return survivors
            .sorted { $0.popularity > $1.popularity }
            .filter { seen.insert($0.item.id).inserted }
            .prefix(8)
            .map(\.item)
    }

    /// Person bio with Known For riding the same response via
    /// append_to_response=combined_credits. A missing name fails the whole
    /// parse; a missing combined_credits block just yields empty knownFor.
    static func personBio(forID id: String, apiKey: String) async -> TMDBPersonBio? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cacheKey = "person:\(trimmed)" as NSString
        if let boxed = personBioCache.object(forKey: cacheKey) { return boxed.value }
        guard let req = makeRequest(path: "/person/\(trimmed)",
                                    queryItems: [URLQueryItem(name: "append_to_response", value: "combined_credits")],
                                    key: apiKey) else { return nil }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let decoded = try? JSONDecoder().decode(PersonResponse.self, from: data),
              let name = nonBlank(decoded.name)
        else { return nil }

        let bio = TMDBPersonBio(
            name: name,
            biography: nonBlank(decoded.biography),
            birthday: nonBlank(decoded.birthday),
            deathday: nonBlank(decoded.deathday),
            placeOfBirth: nonBlank(decoded.placeOfBirth),
            profilePath: nonBlank(decoded.profilePath),
            knownFor: parseKnownFor(decoded.combinedCredits?.cast)
        )
        personBioCache.setObject(Box(bio), forKey: cacheKey)
        debugLog("🎬 TMDB person \(trimmed) -> ok, knownFor \(bio.knownFor.count)")
        return bio
    }

    /// Pure string concatenation, no network and no gating. TMDB omits
    /// profile_path for most minor cast; nil/blank-safe.
    /// Sizes used: w185 strip headshots and Known For tiles, w342 bio
    /// headshot, w500 posters.
    static func profileImageURL(path: String?, size: String = "w185") -> URL? {
        guard let p = path, !p.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(p)")
    }
}


// MARK: - Movies tab helpers (2026-09)
extension VODService {
    /// ISO 8601 with or without fractional seconds (Dispatcharr sends both
    /// shapes depending on the DB backend). nil when unparseable.
    static func parseISODate(_ raw: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: raw)
    }
}


// MARK: - TMDB art cache (Emby-style: resolve once, keep the paths)

/// Persistent title -> TMDB id / poster / backdrop map (Logan 2026-09-04:
/// TMDB art is the priority when a key is set; provider art the fallback).
/// Stores PATHS, not pixels: ~100 bytes a title, so a 5k library is about
/// half a megabyte of JSON in Application Support. Filled by `enrich` in
/// the background after a sweep, throttled under TMDB's rate limit;
/// confirmed misses are kept (retried after 30 days) so a title is never
/// searched twice per month.
// MARK: - Rebuildable on-disk caches

/// Where the app keeps caches it can rebuild from the network. tvOS has no
/// writable Application Support ("You don't have permission to save the
/// file 'Application Support'", device log 2026-09-04 23:46), so the
/// library snapshot and the TMDB art cache live in Caches there. The
/// system may purge Caches under pressure; both files are rebuilt by the
/// next sweep, so that is acceptable.
enum AppCacheDirectory {
    static var url: URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        #endif
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
}

// MARK: - Library snapshot (movies / series lists on disk)

/// Persists the last complete library sweep per playlist so a relaunch
/// shows Movies and TV Shows at once instead of spinning through a
/// multi-minute server sweep (Logan 2026-09-04: "Loading TV shows every
/// time the app relaunches"). The sweep still runs afterwards and
/// replaces the snapshot when it finishes; the store's partial-over-full
/// guard keeps early batches from collapsing the restored list.
enum VODLibraryCache {
    /// Largest catalog written as one JSON snapshot.
    static let maxSnapshotItems = 20_000
    /// Bump when the encoded models change shape; a mismatch is a miss.
    private static let schema = 2

    struct Snapshot: Codable, Sendable {
        var identity: String
        var items: [VODDisplayItem]
        var categories: [VODCategory]
        var at: Date
        /// Dispatcharr change probe recorded with the sweep that wrote this
        /// snapshot: the collection count and the newest row's `created_at`.
        /// The background sweep re-probes and sweeps early when either moved,
        /// regardless of the cadence setting (Logan 2026-09-12). Optional
        /// because snapshots written before the probe existed have neither,
        /// and an unknown baseline must NOT read as "changed".
        var remoteCount: Int? = nil
        var remoteNewest: String? = nil
    }

    /// One file PER SERVER (Logan 2026-09-16): switching the active
    /// playlist must not delete or overwrite another playlist's catalog, so
    /// switching back is instant. A single shared file per kind used to be
    /// rewritten by whichever playlist swept last. Only deleting a server
    /// removes its files.
    private static func fileURL(kind: VODItemType, identity: String) -> URL {
        let base = kind == .movie ? "vod-library-movies" : "vod-library-series"
        return AppCacheDirectory.url.appendingPathComponent("\(base)-\(serverSlug(identity)).json")
    }

    /// The server UUID out of an identity string ("v2|uuid|baseURL|user"),
    /// which is both stable across launches and safe in a file name.
    static func serverSlug(_ identity: String) -> String {
        let parts = identity.split(separator: "|", omittingEmptySubsequences: false)
        let raw = parts.count > 2 ? String(parts[parts.count - 3]) : identity
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        let cleaned = String(raw.filter { allowed.contains($0) })
        return cleaned.isEmpty ? "default" : cleaned
    }

    /// Playlist identity the snapshot is valid for (same shape as
    /// VODStore.beginDisplaying): another server, URL or account is a
    /// different library and must not be served from this file.
    static func identity(for server: ServerConnection) -> String {
        // A non-default profile has its own library cache (Android "<playlist>@<profile>").
        "v\(schema)|\(server.id.uuidString)|\(server.effectiveBaseURL)|\(server.username)\(ProfileOverlay.cacheSuffix(server.id.uuidString))"
    }

    /// Decodes off the main actor. nil when there is no file, it belongs to
    /// another playlist, or it does not decode.
    static func load(kind: VODItemType, identity: String) async -> Snapshot? {
        let url = fileURL(kind: kind, identity: identity)
        return await Task.detached(priority: .userInitiated) { () -> Snapshot? in
            guard let data = try? Data(contentsOf: url),
                  let snap = try? JSONDecoder().decode(Snapshot.self, from: data),
                  snap.identity == identity, !snap.items.isEmpty else { return nil }
            return snap
        }.value
    }

    static func save(kind: VODItemType, identity: String, items: [VODDisplayItem], categories: [VODCategory],
                     remoteCount: Int? = nil, remoteNewest: String? = nil) {
        guard !items.isEmpty else { return }
        // Whole-file encode grows with the catalog; past this size it risks
        // the same allocation failure the TMDB art cache hit. Skip, log.
        guard items.count <= maxSnapshotItems else {
            debugLog("[VOD-CACHE] save skipped: \(items.count) items over cap \(maxSnapshotItems)")
            return
        }
        let url = fileURL(kind: kind, identity: identity)
        let snap = Snapshot(identity: identity, items: items, categories: categories, at: Date(),
                            remoteCount: remoteCount, remoteNewest: remoteNewest)
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snap)
                try data.write(to: url, options: .atomic)
                debugLog("[VOD-CACHE] saved \(items.count) \(kind == .movie ? "movies" : "series") (\(data.count / 1024) KB)")
            } catch {
                debugLog("[VOD-CACHE] save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Every server's files, for a wipe-everything path.
    static func clearAllServers() {
        let dir = AppCacheDirectory.url
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix("vod-library-movies") || name.hasPrefix("vod-library-series") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        debugLog("[VOD-CACHE] cleared every server snapshot")
    }

    /// Drop the on-disk snapshot for specific halves of the library.
    /// Used when a Dispatcharr account loses `vod_movies_enabled` or
    /// `vod_series_enabled`: the in-memory store is cleared at the same
    /// moment, and without this the next launch's `restoreSnapshots`
    /// would republish the catalog the account may no longer see.
    static func clear(kinds: [VODItemType], identity: String) {
        for kind in kinds {
            try? FileManager.default.removeItem(at: fileURL(kind: kind, identity: identity))
            debugLog("[VOD-CACHE] cleared \(kind == .movie ? "movies" : "series") snapshot for \(serverSlug(identity))")
        }
    }
}

// MARK: - Resumable sweep positions (GH #109 parity)

/// Where the uncapped VOD sweep had reached, per category, so a sweep
/// killed by process death (or a playlist switch, or jetsam) resumes
/// instead of walking the whole catalog again. Android does the same:
/// round-robin over the enabled categories with saved positions.
///
/// Tiny file (one integer per category), written every few pages. Lives
/// beside the library snapshot in the rebuildable cache directory, which
/// on tvOS is Caches: Application Support is not writable there.
enum VODSweepProgress {
    /// Bump when the shape changes; a mismatch is a miss.
    private static let schema = 1

    struct State: Codable, Sendable {
        var identity: String
        /// Category name -> next 1-based page to fetch.
        var nextPageByCategory: [String: Int]
        /// Categories whose walk reached the end of the collection.
        var doneCategories: [String]
        var at: Date
    }

    /// One file per server, like the library snapshot: a playlist switch
    /// must not throw away the other playlist's saved positions.
    private static func fileURL(kind: VODItemType, identity: String) -> URL {
        let base = kind == .movie ? "vod-sweep-progress-movies" : "vod-sweep-progress-series"
        return AppCacheDirectory.url.appendingPathComponent(
            "\(base)-\(VODLibraryCache.serverSlug(identity)).json")
    }

    static func identity(for server: ServerConnection) -> String {
        "v\(schema)|" + VODLibraryCache.identity(for: server)
    }

    /// Decodes off the main actor. nil when there is nothing usable.
    static func load(kind: VODItemType, identity: String) async -> State? {
        let url = fileURL(kind: kind, identity: identity)
        return await Task.detached(priority: .userInitiated) { () -> State? in
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(State.self, from: data),
                  state.identity == identity else { return nil }
            return state
        }.value
    }

    static func save(kind: VODItemType, identity: String,
                     nextPageByCategory: [String: Int], doneCategories: [String]) {
        let url = fileURL(kind: kind, identity: identity)
        let state = State(identity: identity, nextPageByCategory: nextPageByCategory,
                          doneCategories: doneCategories, at: Date())
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(state)
                try data.write(to: url, options: .atomic)
            } catch {
                debugLog("[VOD-CAT] progress save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Only a server DELETE should reach this; a playlist switch keeps the
    /// other server's positions on disk.
    static func clear(kind: VODItemType, identity: String) {
        try? FileManager.default.removeItem(at: fileURL(kind: kind, identity: identity))
    }

    static func clear(identity: String) {
        clear(kind: .movie, identity: identity)
        clear(kind: .series, identity: identity)
    }
}

@MainActor
final class TMDBArtCache: ObservableObject {
    static let shared = TMDBArtCache()

    struct Entry: Codable, Sendable {
        var tmdbID: String
        var poster: String
        var backdrop: String
        var at: Date
        /// TMDB's synopsis (the provider's can be in another language).
        var overview: String? = nil
        /// TMDB year, rating ("7.2") and genres; "" when TMDB has none.
        var year: String = ""
        var rating: String = ""
        var genres: String = ""
    }

    /// Bumped (throttled) as entries land so poster cards re-read.
    @Published private(set) var version = 0
    /// In memory, `overview` is always nil: synopses live only in
    /// `overviews` (session LRU) so the cache stays small.
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var dirty = false
    private var saveTask: Task<Void, Never>?
    private var lastSaveAt: Date = .distantPast
    private var enrichTasks: [String: Task<Void, Never>] = [:]

    /// TestFlight crash 1.8.44 (iPad): an uncapped cache (tens of thousands
    /// of titles with full synopses) re-encoded whole on every save until
    /// the allocation failed. Caps keep the file a few MB at most.
    static let maxEntries = 60_000
    static let hardPruneEntries = 40_000
    nonisolated static let maxFileBytes = 8 * 1024 * 1024
    static let overviewLRUCapacity = 500
    static let minSaveInterval: TimeInterval = 30

    /// Synopses fetched this session, newest last. Not persisted.
    private var overviews: [String: String] = [:]
    private var overviewOrder: [String] = []

    /// On-disk row, encoded as a compact array
    /// `[key, poster, backdrop, tmdbID, at]` (at = seconds since 1970).
    struct Row: Codable, Sendable {
        var key: String
        var poster: String
        var backdrop: String
        var tmdbID: String
        var at: Double
        var year = ""
        var rating = ""
        var genres = ""

        init(key: String, entry e: Entry) {
            self.key = key; poster = e.poster; backdrop = e.backdrop
            tmdbID = e.tmdbID; at = e.at.timeIntervalSince1970
            year = e.year; rating = e.rating; genres = e.genres
        }

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            key = try c.decode(String.self)
            poster = try c.decode(String.self)
            backdrop = try c.decode(String.self)
            tmdbID = try c.decode(String.self)
            at = try c.decode(Double.self)
            if !c.isAtEnd { year = try c.decode(String.self) }
            if !c.isAtEnd { rating = try c.decode(String.self) }
            if !c.isAtEnd { genres = try c.decode(String.self) }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(key); try c.encode(poster); try c.encode(backdrop)
            try c.encode(tmdbID); try c.encode(at)
            try c.encode(year); try c.encode(rating); try c.encode(genres)
        }

        var entry: Entry {
            Entry(tmdbID: tmdbID, poster: poster, backdrop: backdrop,
                  at: Date(timeIntervalSince1970: at), overview: nil,
                  year: year, rating: rating, genres: genres)
        }
    }

    struct DiskFile: Codable, Sendable {
        var v: Int
        var rows: [Row]
    }

    private static var fileURL: URL {
        AppCacheDirectory.url.appendingPathComponent("tmdb-art-cache.json")
    }

    /// v3: rows are matched with the title's year (see tmdbSearchTitle).
    /// v4: rows carry TMDB year, rating and genres (TMDB is the source of
    /// truth for VOD metadata once matched, Logan 2026-11-03).
    nonisolated static let diskVersion = 4

    static func key(for item: VODDisplayItem) -> String {
        (item.type == .movie ? "m:" : "t:") + LibraryMatcher.cleanTitle(item.name)
    }

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: Self.fileURL) else { return }
        if let file = try? JSONDecoder().decode(DiskFile.self, from: data), file.v < Self.diskVersion {
            // v2 rows were matched on the title WITHOUT its year, so "#Unknown
            // (2022)" cached the 2011 "Unknown" art (iPad 2026-11-03). Drop
            // them once; enrichment re-resolves with the year.
            dirty = true
            debugLog("[TMDB-ART] dropping v\(file.v) cache (\(file.rows.count) entries), rows were matched without the year")
        } else if let file = try? JSONDecoder().decode(DiskFile.self, from: data) {
            var map: [String: Entry] = [:]
            map.reserveCapacity(file.rows.count)
            for r in file.rows { map[r.key] = r.entry }
            entries = map
        } else if let legacy = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // Pre-1.8.45 format: a dictionary of structs with synopses.
            // Strip the synopses and rewrite in the compact format.
            entries = legacy.mapValues { var e = $0; e.overview = nil; return e }
            dirty = true
            debugLog("[TMDB-ART] migrating legacy cache (\(legacy.count) entries, \(data.count / 1024) KB)")
        }
        if prune(to: Self.maxEntries) { dirty = true }
        if dirty { scheduleSave() }
    }

    /// Keeps at most `limit` entries: confirmed misses (empty poster) go
    /// first, then the oldest by `at`. Returns true when anything was dropped.
    @discardableResult
    private func prune(to limit: Int) -> Bool {
        guard entries.count > limit else { return false }
        let before = entries.count
        let kept = entries.sorted { a, b in
            let ah = !a.value.poster.isEmpty, bh = !b.value.poster.isEmpty
            if ah != bh { return ah }
            return a.value.at > b.value.at
        }.prefix(limit)
        entries = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        debugLog("[TMDB-ART] pruned \(before - entries.count) entries (now \(entries.count))")
        return true
    }

    func entry(for item: VODDisplayItem) -> Entry? {
        loadIfNeeded()
        return entries[Self.key(for: item)]
    }

    func posterURL(for item: VODDisplayItem, size: String = "w500") -> URL? {
        guard let e = entry(for: item), !e.poster.isEmpty else { return nil }
        return TMDBService.imageURL(path: e.poster, size: size)
    }

    func backdropURL(for item: VODDisplayItem, size: String = "w1280") -> URL? {
        guard let e = entry(for: item), !e.backdrop.isEmpty else { return nil }
        return TMDBService.imageURL(path: e.backdrop, size: size)
    }

    /// Session-only: nil when the synopsis was not fetched this launch, and
    /// callers fetch details on demand as they do for misses.
    func overview(for item: VODDisplayItem) -> String? {
        guard let o = overviews[Self.key(for: item)], !o.isEmpty else { return nil }
        return o
    }

    /// TMDB-first metadata for cards (nil: no match or TMDB lacks it).
    func year(for item: VODDisplayItem) -> String? {
        guard TMDBPosters.isEnabled, let e = entry(for: item), !e.year.isEmpty else { return nil }
        return e.year
    }
    func rating(for item: VODDisplayItem) -> String? {
        guard TMDBPosters.isEnabled, let e = entry(for: item), !e.rating.isEmpty else { return nil }
        return e.rating
    }
    func genres(for item: VODDisplayItem) -> String? {
        guard TMDBPosters.isEnabled, let e = entry(for: item), !e.genres.isEmpty else { return nil }
        return e.genres
    }

    func tmdbID(for item: VODDisplayItem) -> String? {
        guard let e = entry(for: item), !e.tmdbID.isEmpty else { return nil }
        return e.tmdbID
    }

    private func rememberOverview(_ text: String?, key: String) {
        guard let text, !text.isEmpty else { return }
        if overviews.updateValue(text, forKey: key) != nil {
            overviewOrder.removeAll { $0 == key }
        }
        overviewOrder.append(key)
        while overviewOrder.count > Self.overviewLRUCapacity {
            overviews.removeValue(forKey: overviewOrder.removeFirst())
        }
    }

    private func store(_ e: Entry, key: String) {
        rememberOverview(e.overview, key: key)
        var slim = e
        slim.overview = nil
        entries[key] = slim
        dirty = true
        scheduleSave()
    }

    /// 2 s debounce after the last change, and at most one save per 30 s
    /// while enrichment keeps storing.
    private func scheduleSave() {
        guard saveTask == nil else { return }
        let sinceLast = Date().timeIntervalSince(lastSaveAt)
        let delay = max(2, Self.minSaveInterval - sinceLast)
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            saveTask = nil
            guard dirty else { return }
            dirty = false
            version += 1
            prune(to: Self.maxEntries)
            guard entries.count <= Self.maxEntries else {
                debugLog("[TMDB-ART] save skipped: \(entries.count) entries over cap")
                return
            }
            lastSaveAt = Date()
            let rows = entries.map { Row(key: $0.key, entry: $0.value) }
            let url = Self.fileURL
            Task.detached(priority: .utility) {
                let data: Data
                do {
                    data = try JSONEncoder().encode(DiskFile(v: Self.diskVersion, rows: rows))
                } catch {
                    debugLog("[TMDB-ART] encode failed: \(error.localizedDescription)")
                    return
                }
                if data.count > TMDBArtCache.maxFileBytes {
                    debugLog("[TMDB-ART] save skipped: \(data.count / 1024) KB over \(TMDBArtCache.maxFileBytes / 1024) KB, pruning harder")
                    await TMDBArtCache.shared.pruneHardAndSave()
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                    debugLog("[TMDB-ART] saved \(rows.count) entries (\(data.count / 1024) KB)")
                } catch {
                    debugLog("[TMDB-ART] save failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func pruneHardAndSave() {
        guard entries.count > Self.hardPruneEntries else { return }
        prune(to: Self.hardPruneEntries)
        dirty = true
        scheduleSave()
    }

    /// Catalog-paged variant of `enrich`. The VOD catalog no longer fits in
    /// memory, so the art pass walks it with a keyset query a few hundred
    /// rows at a time and resolves each page before asking for the next.
    /// A new call for the same kind replaces a running pass.
    func enrichCatalog(playlistKey: String, isMovie: Bool, priority: [VODDisplayItem] = []) {
        guard TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        loadIfNeeded()
        let kindKey = isMovie ? "movie" : "series"
        enrichTasks[kindKey]?.cancel()
        let kind: VODItemType = isMovie ? .movie : .series
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        debugLog("[TMDB-ART] enrich \(kindKey): walking the catalog a page at a time")
        enrichTasks[kindKey] = Task { @MainActor in
            var resolved = 0
            var seen = Set<String>()
            var afterID: Int64 = 0
            var page = priority
            var morePages = true
            while !Task.isCancelled {
                if page.isEmpty {
                    guard morePages else { break }
                    let next = await VODCatalogStore.shared.artPage(
                        playlistKey: playlistKey, kind: kind, afterID: afterID, limit: 400)
                    if next.rows.isEmpty { break }
                    afterID = next.lastID
                    morePages = next.rows.count == 400
                    page = next.rows
                }
                let batch = page
                page = []
                for item in batch {
                    guard !Task.isCancelled else { return }
                    let k = Self.key(for: item)
                    guard seen.insert(k).inserted else { continue }
                    if let e = entries[k], !(e.poster.isEmpty && e.at < cutoff) { continue }
                    if let e = await TMDBService.lookupArt(title: item.tmdbSearchTitle, isMovie: isMovie, apiKey: apiKey) {
                        store(e, key: k)
                        resolved += 1
                    } else {
                        // Transport failure or 429: back off and keep going.
                        try? await Task.sleep(for: .seconds(2))
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
            debugLog("[TMDB-ART] enrich \(kindKey): done, \(resolved) resolved")
        }
    }

    /// Resolves every title not yet cached (or whose miss is older than
    /// 30 days). One pass per library kind at a time; a new call replaces
    /// a running pass (the library republished). About 12 requests per
    /// second, well under TMDB's limit, so a 5k library takes ~7 minutes
    /// once and nothing on later launches.
    func enrich(_ items: [VODDisplayItem], isMovie: Bool, priority: [VODDisplayItem] = []) {
        guard TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        loadIfNeeded()
        let kindKey = isMovie ? "movie" : "series"
        enrichTasks[kindKey]?.cancel()
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        let ordered = priority + items
        var seen = Set<String>()
        let todo: [(key: String, title: String)] = ordered.compactMap { item in
            let k = Self.key(for: item)
            guard seen.insert(k).inserted else { return nil }
            if let e = entries[k], !(e.poster.isEmpty && e.at < cutoff) { return nil }
            return (k, item.tmdbSearchTitle)
        }
        guard !todo.isEmpty else { return }
        debugLog("[TMDB-ART] enrich \(kindKey): \(todo.count) of \(ordered.count) titles to resolve")
        enrichTasks[kindKey] = Task { @MainActor in
            var resolved = 0
            for (k, title) in todo {
                guard !Task.isCancelled else { return }
                if let e = await TMDBService.lookupArt(title: title, isMovie: isMovie, apiKey: apiKey) {
                    store(e, key: k)
                    resolved += 1
                } else {
                    // Transport failure or 429: back off and keep going.
                    try? await Task.sleep(for: .seconds(2))
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
            debugLog("[TMDB-ART] enrich \(kindKey): done, \(resolved) resolved")
        }
    }
}

// MARK: - TMDB keyword discovery (seasonal Collections)

extension TMDBService {

    private struct KeywordSearchResponse: Decodable {
        let results: [Hit]?
        struct Hit: Decodable {
            let id: Int?
            let name: String?
        }
    }

    private struct DiscoverResponse: Decodable {
        let results: [Row]?
        let totalPages: Int?
        struct Row: Decodable { let id: Int? }
        enum CodingKeys: String, CodingKey {
            case results
            case totalPages = "total_pages"
        }
    }

    /// Successful lookups only, keyed by the sorted keyword list. A failed or
    /// cancelled walk is never stored, so it retries next time.
    /// Kept in memory and on disk for a week. Walking TMDB for a holiday's tags takes about
    /// 15 s on a TV (up to 80 pages), and an in-memory copy paid that on every launch.
    private final class KeywordCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Set<String>] = [:]
        static let maxAge: TimeInterval = 7 * 24 * 60 * 60

        private func file(_ key: String) -> URL {
            let dir = AppCacheDirectory.url.appendingPathComponent("tmdb-keywords", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safe = String(key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
            return dir.appendingPathComponent(String(safe.prefix(120)) + ".txt")
        }

        func get(_ key: String) -> Set<String>? {
            lock.lock(); defer { lock.unlock() }
            if let hit = storage[key] { return hit }
            let url = file(key)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attrs[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) < Self.maxAge,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let ids = Set(text.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
            guard !ids.isEmpty else { return nil }
            storage[key] = ids
            return ids
        }

        func set(_ key: String, _ value: Set<String>) {
            lock.lock(); defer { lock.unlock() }
            storage[key] = value
            guard !value.isEmpty else { return }
            try? value.sorted().joined(separator: "\n").write(to: file(key), atomically: true, encoding: .utf8)
        }
    }
    private static let keywordCache = KeywordCache()

    /// TMDB movie ids tagged with ANY of `names` (a holiday's keywords).
    ///
    /// Each name is resolved by EXACT match via `/search/keyword` (the search
    /// is fuzzy, and e.g. "easter" would otherwise land on "easter island");
    /// names TMDB does not have are skipped. The resolved ids are OR-combined
    /// into one `/discover/movie` query (`with_keywords=1|2|3`) and paged by
    /// popularity, up to `maxPages` pages (20 titles each), in parallel
    /// batches of 8. Returns an empty set when nothing resolves.
    static func movieIDs(forKeywords names: [String], apiKey: String, maxPages: Int = 80) async -> Set<String> {
        let wanted = names.map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return [] }
        let cacheKey = wanted.sorted().joined(separator: "|")
        if let hit = keywordCache.get(cacheKey) { return hit }

        // 1. Exact-name keyword ids.
        var keywordIDs: [Int] = []
        await withTaskGroup(of: Int?.self) { group in
            for name in wanted {
                group.addTask {
                    guard let req = makeRequest(path: "/search/keyword",
                                                queryItems: [URLQueryItem(name: "query", value: name)],
                                                key: apiKey),
                          let (data, resp) = try? await session.data(for: req),
                          let http = resp as? HTTPURLResponse, http.statusCode == 200,
                          let decoded = try? JSONDecoder().decode(KeywordSearchResponse.self, from: data)
                    else { return nil }
                    return decoded.results?.first { $0.name?.lowercased() == name }?.id
                }
            }
            for await id in group { if let id { keywordIDs.append(id) } }
        }
        guard !keywordIDs.isEmpty, !Task.isCancelled else { return [] }
        let joined = keywordIDs.sorted().map(String.init).joined(separator: "|")

        // 2. Discover, paged.
        func page(_ n: Int) async -> DiscoverResponse? {
            guard let req = makeRequest(path: "/discover/movie", queryItems: [
                URLQueryItem(name: "with_keywords", value: joined),
                URLQueryItem(name: "sort_by", value: "popularity.desc"),
                URLQueryItem(name: "include_adult", value: "false"),
                URLQueryItem(name: "page", value: String(n)),
            ], key: apiKey),
                  let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200
            else { return nil }
            return try? JSONDecoder().decode(DiscoverResponse.self, from: data)
        }

        var ids = Set<String>()
        guard let first = await page(1) else { return [] }
        for row in first.results ?? [] { if let id = row.id { ids.insert(String(id)) } }
        let lastPage = min(first.totalPages ?? 1, maxPages)
        var complete = true
        var next = 2
        let batch = 8
        while next <= lastPage, !Task.isCancelled {
            let upper = min(next + batch - 1, lastPage)
            var results: [DiscoverResponse?] = []
            await withTaskGroup(of: DiscoverResponse?.self) { group in
                for n in next...upper { group.addTask { await page(n) } }
                for await r in group { results.append(r) }
            }
            for r in results {
                guard let r else { complete = false; continue }
                for row in r.results ?? [] { if let id = row.id { ids.insert(String(id)) } }
            }
            next = upper + 1
        }
        if complete, !Task.isCancelled { keywordCache.set(cacheKey, ids) }
        debugLog("🎄 TMDB keywords \(wanted) -> \(keywordIDs.count) resolved, \(ids.count) movies")
        return ids
    }
}

// MARK: - Browse tile art (studio and network logos, collection backdrops)

extension TMDBService {
    /// One GET with the user's key as its credential (bearer or api_key, as makeRequest picks).
    /// Nil on any failure. Nothing here logs the request, which carries the key.
    private static func browseArtData(_ path: String, _ query: [URLQueryItem] = [], apiKey: String) async -> Data? {
        guard let req = makeRequest(path: path, queryItems: query, key: apiKey),
              let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return data
    }

    /// A studio's (/company) or network's (/network) logo at w300, or nil.
    static func browseLogoURL(brandID: Int, isStudio: Bool, apiKey: String) async -> String? {
        guard let data = await browseArtData("/\(isStudio ? "company" : "network")/\(brandID)", apiKey: apiKey) else { return nil }
        return BrowseArtParse.logoURL(data)
    }

    /// The w780 backdrop of the most popular movie tagged with any of `keywords`, each resolved by
    /// exact name, or nil.
    static func browseBackdropURL(keywords: [String], apiKey: String) async -> String? {
        var ids: [Int] = []
        for name in keywords {
            guard !Task.isCancelled else { return nil }
            guard let data = await browseArtData("/search/keyword", [URLQueryItem(name: "query", value: name)], apiKey: apiKey),
                  let id = BrowseArtParse.keywordID(data, name: name) else { continue }
            ids.append(id)
        }
        guard !ids.isEmpty, let data = await browseArtData("/discover/movie", [
            // URLComponents sends the "|" as %7C: any of the keywords.
            URLQueryItem(name: "with_keywords", value: ids.map(String.init).joined(separator: "|")),
            URLQueryItem(name: "include_adult", value: "false"),
            URLQueryItem(name: "sort_by", value: "popularity.desc"),
            URLQueryItem(name: "page", value: "1"),
        ], apiKey: apiKey) else { return nil }
        return BrowseArtParse.backdropURL(data)
    }
}

import Foundation

/// Reads Plex responses. Every function returns nil or an empty result for a body it cannot read,
/// and skips single rows that are missing what is needed to show or play them.
enum PlexParser {
    static func pin(_ body: String) -> PlexPin? {
        guard let o = root(body), let id = o.int64("id"), let code = o.str("code") else { return nil }
        return PlexPin(id: id, code: code)
    }

    /// The token once the code has been entered, nil while still waiting.
    static func pinToken(_ body: String) -> String? { root(body)?.str("authToken") }

    static func account(_ body: String) -> PlexAccount? {
        guard let o = root(body) else { return nil }
        guard let name = o.str("friendlyName") ?? o.str("title") ?? o.str("username") else { return nil }
        let active = (o["subscription"] as? [String: Any])?.flag("active") == true
        return PlexAccount(name: name, subscriptionActive: active)
    }

    /// Only entries that provide a server and have a way to reach it.
    /// Nil for a body that is not Plex's list, which must not read as "no servers".
    static func servers(_ body: String) -> [PlexServer]? {
        guard let list = parse(body) as? [Any] else { return nil }
        return list.compactMap { el -> PlexServer? in
            guard let o = el as? [String: Any] else { return nil }
            guard (o.str("provides") ?? "").split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "server" }) else { return nil }
            let connections = o.objects("connections").compactMap { c -> PlexConnection? in
                guard let uri = c.str("uri") else { return nil }
                return PlexConnection(uri: uri, local: c.flag("local"), relay: c.flag("relay"))
            }
            guard !connections.isEmpty, let id = o.str("clientIdentifier"), let token = o.str("accessToken") else { return nil }
            return PlexServer(id: id, name: o.str("name") ?? "Server", owned: o.flag("owned"), accessToken: token, connections: connections)
        }
    }

    /// Whether the server's owner has a Plex Pass, from the server's root document.
    static func serverHasPass(_ body: String) -> Bool { container(body)?.flag("myPlexSubscription") == true }

    static func libraries(_ body: String) -> [ServerLibrary] {
        (container(body)?.objects("Directory") ?? []).compactMap { d in
            let type: ServerLibraryType
            switch d.str("type") {
            case "movie": type = .movie
            case "show": type = .show
            default: return nil
            }
            guard let key = d.str("key") else { return nil }
            return ServerLibrary(key: key, title: d.str("title") ?? "Library", type: type)
        }
    }

    static func intro(_ body: String) -> IntroMarker? {
        for item in container(body)?.objects("Metadata") ?? [] {
            for marker in item.objects("Marker") where marker.str("type") == "intro" {
                if let start = marker.int64("startTimeOffset"), let end = marker.int64("endTimeOffset"), end > start {
                    return IntroMarker(startMs: start, endMs: end)
                }
            }
        }
        return nil
    }

    /// The watchlist and catalog search answers: every movie or show found, wherever the answer nests it.
    static func watchlist(_ body: String) -> [PlexWatch] { metadata(parse(body)).compactMap(watch) }

    private static func metadata(_ el: Any?) -> [[String: Any]] {
        if let o = el as? [String: Any] {
            return o.flatMap { key, value -> [[String: Any]] in
                if key == "Metadata", let list = value as? [Any] { return list.compactMap { $0 as? [String: Any] } }
                // Catalog search wraps each hit as {"score": ..., "Metadata": {one title}}.
                if key == "Metadata", let one = value as? [String: Any] { return [one] }
                return metadata(value)
            }
        }
        if let a = el as? [Any] { return a.flatMap { metadata($0) } }
        return []
    }

    private static func watch(_ o: [String: Any]) -> PlexWatch? {
        let isMovie: Bool
        switch o.str("type") {
        case "movie": isMovie = true
        case "show": isMovie = false
        default: return nil
        }
        guard let key = o.str("ratingKey") ?? o.str("guid").map({ String($0.split(separator: "/").last ?? "") }),
              !key.isEmpty, let title = o.str("title") else { return nil }
        var tmdb: String?
        for g in o.objects("Guid") {
            if let id = g.str("id"), id.hasPrefix("tmdb://") { tmdb = String(id.dropFirst("tmdb://".count)); break }
        }
        return PlexWatch(discoverKey: key, isMovie: isMovie, title: title, year: o.int("year"), tmdbId: tmdb)
    }

    static func page(_ body: String) -> ServerPage? {
        guard let c = container(body) else { return nil }
        let items = c.objects("Metadata").compactMap(item)
        return ServerPage(items: items, totalSize: c.int("totalSize") ?? c.int("size") ?? items.count)
    }

    private static func item(_ o: [String: Any]) -> ServerItem? {
        guard let type = ServerItemType(rawValue: o.str("type") ?? ""),
              let ratingKey = o.str("ratingKey"), let title = o.str("title") else { return nil }
        var part: String?
        outer: for m in o.objects("Media") {
            for p in m.objects("Part") {
                if let k = p.str("key") { part = k; break outer }
            }
        }
        var tmdb: String?
        for g in o.objects("Guid") {
            if let id = g.str("id"), id.hasPrefix("tmdb://") { tmdb = String(id.dropFirst("tmdb://".count)); break }
        }
        let episode = type == .episode
        return ServerItem(
            ratingKey: ratingKey, type: type, title: title, year: o.int("year"), thumb: o.str("thumb"),
            summary: o.str("summary"), partKey: part,
            season: episode ? o.int("parentIndex") : nil, episode: episode ? o.int("index") : nil,
            tmdbId: tmdb, durationMs: o.int64("duration") ?? 0, viewOffsetMs: o.int64("viewOffset") ?? 0,
            viewCount: o.int("viewCount") ?? 0, lastViewedAt: o.int64("lastViewedAt") ?? 0,
            addedAt: o.int64("addedAt") ?? 0,
            showKey: episode ? o.str("grandparentRatingKey") : nil,
            showTitle: episode ? o.str("grandparentTitle") : nil,
            showThumb: episode ? o.str("grandparentThumb") : nil)
    }

    private static func parse(_ body: String) -> Any? {
        guard let data = body.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
    private static func root(_ body: String) -> [String: Any]? { parse(body) as? [String: Any] }
    private static func container(_ body: String) -> [String: Any]? { root(body)?["MediaContainer"] as? [String: Any] }
}

// Shared JSON helpers (also used by SeerrParser).
extension Dictionary where Key == String, Value == Any {
    /// A non-blank string. Numbers read as their text, as Plex sends ids either way.
    func str(_ key: String) -> String? {
        switch self[key] {
        case let s as String: return s.trimmingCharacters(in: .whitespaces).isEmpty ? nil : s
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
        default: return nil
        }
    }
    func int64(_ key: String) -> Int64? {
        switch self[key] {
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.int64Value
        // A number too large to hold is no number.
        case let s as String: return Int64(s) ?? Double(s).flatMap { Int64(exactly: $0.rounded(.towardZero)) }
        default: return nil
        }
    }
    func int(_ key: String) -> Int? { int64(key).map { Int($0) } }
    /// Plex sends booleans as true/false or as 1/0, depending on the endpoint.
    func flag(_ key: String) -> Bool {
        switch self[key] {
        case let n as NSNumber: return n.boolValue
        case let s as String: return s == "1" || s.lowercased() == "true"
        default: return false
        }
    }
    func objects(_ key: String) -> [[String: Any]] { (self[key] as? [Any])?.compactMap { $0 as? [String: Any] } ?? [] }
}

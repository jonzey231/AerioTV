import Foundation

/// Reads Emby answers (the fixtures' README says where each shape comes from). Every function
/// returns nil for a body it cannot read and skips single rows missing what is needed to show or
/// play them. Positions are ticks (10,000 to a millisecond) and dates ISO 8601; both become the
/// app's milliseconds and Unix seconds here. Ported from the Android app (core/media/emby/EmbyParser.kt).
enum EmbyParser {
    static let ticksPerMs: Int64 = 10_000

    static func serverInfo(_ body: String) -> EmbyServerInfo? {
        guard let o = root(body), let id = o.str("Id") else { return nil }
        // Emby 4.10 sends a list (empty when it cannot tell); older servers a single address.
        let local = o.str("LocalAddress") ?? (o["LocalAddresses"] as? [Any])?.compactMap { $0 as? String }.first
        return EmbyServerInfo(id: id, name: o.str("ServerName") ?? "Emby", version: o.str("Version"), localAddress: local)
    }

    static func users(_ body: String) -> [EmbyServerUser]? {
        rows(body)?.compactMap { u in
            guard let id = u.str("Id"), let name = u.str("Name") else { return nil }
            return EmbyServerUser(id: id, name: name, hasPassword: u.flag("HasPassword"))
        }
    }

    static func signIn(_ body: String) -> EmbySignIn? {
        guard let o = root(body), let user = o["User"] as? [String: Any], let token = o.str("AccessToken"),
              let id = user.str("Id"), let server = o.str("ServerId") ?? user.str("ServerId") else { return nil }
        return EmbySignIn(token: token, userId: id, userName: user.str("Name") ?? "", serverId: server)
    }

    /// Movie and show libraries only; music, mixed folders and the rest are skipped.
    static func libraries(_ body: String) -> [ServerLibrary]? {
        guard let o = root(body), o["Items"] is [Any] else { return nil }
        return o.objects("Items").compactMap { v in
            let type: ServerLibraryType
            switch v.str("CollectionType")?.lowercased() {
            case "movies": type = .movie
            case "tvshows": type = .show
            default: return nil
            }
            return v.str("Id").map { ServerLibrary(key: $0, title: v.str("Name") ?? "Library", type: type) }
        }
    }

    /// A `{Items, TotalRecordCount}` answer.
    static func page(_ body: String) -> ServerPage? {
        guard let o = root(body), o["Items"] is [Any] else { return nil }
        let items = o.objects("Items").compactMap(item)
        return ServerPage(items: items, totalSize: o.int("TotalRecordCount") ?? items.count)
    }

    /// A bare array of items (`/Items/Latest`).
    static func list(_ body: String) -> [ServerItem]? { rows(body)?.compactMap(item) }

    static func one(_ body: String) -> ServerItem? { root(body).flatMap(item) }

    /// The intro, from an item read with its chapters.
    static func intro(_ body: String) -> IntroMarker? {
        guard let o = root(body) else { return nil }
        var chapters = o.objects("Chapters")
        if chapters.isEmpty { chapters = o.objects("MediaSources").first?.objects("Chapters") ?? [] }
        func at(_ marker: String) -> Int64? {
            chapters.first { $0.str("MarkerType") == marker }?.int64("StartPositionTicks")
        }
        guard let from = at("IntroStart"), let to = at("IntroEnd"), to > from else { return nil }
        return IntroMarker(startMs: from / ticksPerMs, endMs: to / ticksPerMs)
    }

    /// A user's own name (`/Users/{id}`).
    static func userName(_ body: String) -> String? { root(body)?.str("Name") }

    // MARK: Emby Connect

    /// A new code (`POST /service/pin`).
    static func pinCreated(_ body: String) -> EmbyPin? {
        guard let o = root(body), let code = o.str("Pin"), let device = o.str("DeviceId") else { return nil }
        return EmbyPin(code: code, deviceId: device)
    }

    /// Whether the code has been entered: true, false, or nil once it has expired or on a bad answer.
    static func pinConfirmed(_ body: String) -> Bool? {
        guard let o = root(body), !o.flag("IsExpired") else { return nil }
        return o.flag("IsConfirmed")
    }

    /// The account behind an entered code (`POST /service/pin/authenticate`).
    static func pinExchanged(_ body: String) -> EmbyConnectAccount? {
        guard let o = root(body), let id = o.str("UserId"), let token = o.str("AccessToken") else { return nil }
        return EmbyConnectAccount(userId: id, token: token)
    }

    /// The servers an account can use (`GET /service/servers`), a bare array.
    static func connectServers(_ body: String) -> [EmbyConnectServer]? {
        rows(body)?.compactMap { o in
            let remote = o.str("Url"), local = o.str("LocalAddress")
            guard let id = o.str("SystemId"), let key = o.str("AccessKey"), local != nil || remote != nil else { return nil }
            return EmbyConnectServer(id: id, name: o.str("Name") ?? "Emby", localAddress: local, remoteAddress: remote, accessKey: key)
        }
    }

    /// The server's own user and token for a Connect account (`GET /Connect/Exchange`).
    static func connectExchanged(_ body: String) -> (userId: String, token: String)? {
        guard let o = root(body), let id = o.str("LocalUserId"), let token = o.str("AccessToken") else { return nil }
        return (id, token)
    }

    // MARK: Items

    private static func item(_ o: [String: Any]) -> ServerItem? {
        let type: ServerItemType
        switch o.str("Type") {
        case "Movie": type = .movie
        case "Series": type = .show
        case "Episode": type = .episode
        default: return nil
        }
        guard let id = o.str("Id"), let title = o.str("Name") else { return nil }
        let user = o["UserData"] as? [String: Any] ?? [:]
        let played = user.flag("Played")
        let episode = type == .episode
        let series = episode ? o.str("SeriesId") : nil
        let ids = o["ProviderIds"] as? [String: Any] ?? [:]
        let tmdb: String? = ids.keys.first { $0.lowercased() == "tmdb" }.flatMap { ids.str($0) }
        let thumb: String? = (o["ImageTags"] as? [String: Any])?.str("Primary").map { image(id, $0) }
        let showThumb: String? = series.flatMap { key in o.str("SeriesPrimaryImageTag").map { image(key, $0) } }
        let part: String? = type == .show ? nil : stream(id, o.objects("MediaSources").first?.str("Id"))
        return ServerItem(
            ratingKey: id, type: type, title: title, year: o.int("ProductionYear"),
            thumb: thumb, summary: o.str("Overview"), partKey: part,
            season: episode ? o.int("ParentIndexNumber") : nil, episode: episode ? o.int("IndexNumber") : nil,
            tmdbId: tmdb,
            durationMs: (o.int64("RunTimeTicks") ?? 0) / ticksPerMs,
            // A watched title is not part way: Emby keeps no position once it is played.
            viewOffsetMs: played ? 0 : (user.int64("PlaybackPositionTicks") ?? 0) / ticksPerMs,
            viewCount: played ? max(user.int("PlayCount") ?? 0, 1) : 0,
            lastViewedAt: seconds(user.str("LastPlayedDate")),
            addedAt: seconds(o.str("DateCreated")),
            showKey: series,
            showTitle: episode ? o.str("SeriesName") : nil,
            showThumb: showThumb)
    }

    /// The server path of an item's primary image; the tag lets it be cached for good.
    private static func image(_ id: String, _ tag: String) -> String { "/Items/\(enc(id))/Images/Primary?tag=\(enc(tag))" }

    /// The original file, sent as it is.
    private static func stream(_ id: String, _ mediaSourceId: String?) -> String {
        "/Videos/\(enc(id))/stream?Static=true" + (mediaSourceId.map { "&MediaSourceId=\(enc($0))" } ?? "")
    }

    /// Unix seconds of an ISO 8601 date such as "2026-12-19T09:00:00.0000000Z", 0 when absent or
    /// unreadable. Emby sends 0001-01-01 for "never"; that and anything before 1970 is no date.
    /// Read by hand: a library holds thousands, and the system's formatter is slow and reads no
    /// more than three decimals.
    static func seconds(_ iso: String?) -> Int64 {
        guard let iso else { return 0 }
        let text = Array(iso.utf8)
        func number(_ at: Int, _ count: Int) -> Int64? {
            guard at + count <= text.count else { return nil }
            var n: Int64 = 0
            for c in text[at..<(at + count)] {
                guard (48...57).contains(c) else { return nil }
                n = n * 10 + Int64(c - 48)
            }
            return n
        }
        guard text.count >= 20, text[4] == 45, text[7] == 45, text[10] == 84, text[13] == 58, text[16] == 58,
              let y = number(0, 4), let mo = number(5, 2), let d = number(8, 2), let h = number(11, 2),
              let mi = number(14, 2), let s = number(17, 2), (1...12).contains(mo), (1...31).contains(d),
              h < 24, mi < 60, s < 61 else { return 0 }
        var at = 19
        if text[at] == 46 {
            at += 1
            while at < text.count, (48...57).contains(text[at]) { at += 1 }
        }
        guard at < text.count else { return 0 }
        var offset: Int64 = 0
        if text[at] == 43 || text[at] == 45 {
            guard let oh = number(at + 1, 2), let om = number(at + 4, 2) else { return 0 }
            offset = (oh * 3600 + om * 60) * (text[at] == 43 ? 1 : -1)
        } else if text[at] != 90 {
            return 0
        }
        // Days since 1970 of a Gregorian date, counting years from March.
        let year = mo > 2 ? y : y - 1
        let era = year / 400, yoe = year - era * 400
        let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + d - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        return max(0, days * 86_400 + h * 3600 + mi * 60 + s - offset)
    }

    /// Percent-encodes one value of an address.
    static func enc(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func parse(_ body: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed])
    }
    private static func root(_ body: String) -> [String: Any]? { parse(body) as? [String: Any] }
    private static func rows(_ body: String) -> [[String: Any]]? {
        (parse(body) as? [Any])?.compactMap { $0 as? [String: Any] }
    }
}

import Foundation

/// Reads request server responses. Returns nil for a body it cannot read, and skips single rows
/// that are not a movie or show or lack what is needed to show them.
enum SeerrParser {
    private static let declined = 3
    private static let seasonAvailable = 5

    static func page(_ body: String) -> SeerrPage? {
        guard let root = object(body), let results = root["results"] as? [Any] else { return nil }
        return SeerrPage(
            items: results.compactMap { ($0 as? [String: Any]).flatMap { title($0, type: $0.str("mediaType")) } },
            page: root.int("page") ?? 1,
            totalPages: root.int("totalPages") ?? 1)
    }

    /// A movie or show page. The answer does not say which it is, so the caller does.
    static func detail(_ body: String, isMovie: Bool, now: Date = Date()) -> SeerrDetail? {
        guard let root = object(body), let t = title(root, type: isMovie ? "movie" : "tv", now: now) else { return nil }
        return SeerrDetail(title: t, seasons: isMovie ? [] : seasons(root), nextEpisode: isMovie ? nil : nextEpisode(root))
    }

    /// The signed-in user's id, from the "who am I" answer.
    static func keywordId(_ body: String, name: String) -> Int? {
        guard let data = body.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else { return nil }
        let hit = results.first { ($0["name"] as? String)?.caseInsensitiveCompare(name) == .orderedSame }
        return (hit?["id"] as? NSNumber)?.intValue
    }

    /// What `/settings/public` says the server is set up for; nil when it does not say.
    static func mediaServerType(_ body: String) -> Int? { object(body)?.int("mediaServerType") }

    static func userId(_ body: String) -> Int? { object(body)?.int("id") }

    static func requests(_ body: String, now: Date = Date()) -> [SeerrRequestItem]? {
        guard let root = object(body), let results = root["results"] as? [Any] else { return nil }
        return results.compactMap { r -> SeerrRequestItem? in
            guard let request = r as? [String: Any], let media = request["media"] as? [String: Any] else { return nil }
            let movie: Bool
            switch request.str("type") ?? media.str("mediaType") {
            case "movie": movie = true
            case "tv": movie = false
            default: return nil
            }
            guard let tmdb = media.int("tmdbId"), let status = request.int("status") else { return nil }
            // The 4K copy of a title has its own status and download beside the usual one's.
            let fourK = request.flag("is4k")
            return SeerrRequestItem(tmdbId: tmdb, isMovie: movie, status: status,
                                    media: .of(media.int(fourK ? "status4k" : "status")),
                                    download: download(media, now: now, fourK: fourK),
                                    seasonsDone: seasonsDone(request))
        }
    }

    /// The request's own seasons each carry a status; the show-level one stays "partly available"
    /// while later seasons are still missing, so it cannot say whether this request is finished.
    private static func seasonsDone(_ request: [String: Any]) -> Bool {
        let states = request.objects("seasons").map { $0.int("status") }
        return !states.isEmpty && states.allSatisfy { $0 == seasonAvailable }
    }

    private static func nextEpisode(_ show: [String: Any]) -> SeerrNextEpisode? {
        guard let next = show["nextEpisodeToAir"] as? [String: Any],
              let date = DayStamp(next.str("airDate")),
              let season = next.int("seasonNumber"), let episode = next.int("episodeNumber") else { return nil }
        return SeerrNextEpisode(season: season, episode: episode, airDate: date)
    }

    private static func seasons(_ show: [String: Any]) -> [SeerrSeason] {
        let media = show["mediaInfo"] as? [String: Any]
        var states: [Int: SeerrStatus] = [:]
        for s in media?.objects("seasons") ?? [] {
            if let n = s.int("seasonNumber") { states[n] = .of(s.int("status")) }
        }
        // A request the server declined (3) leaves its seasons open to ask for again.
        var asked = Set<Int>()
        // A request for the 4K copy leaves the usual one open to ask for too.
        for r in media?.objects("requests") ?? [] where r.int("status") != declined && !r.flag("is4k") {
            for s in r.objects("seasons") { if let n = s.int("seasonNumber") { asked.insert(n) } }
        }
        return show.objects("seasons").compactMap { season -> SeerrSeason? in
            guard let number = season.int("seasonNumber"), number > 0 else { return nil } // specials
            let state = states[number]
            let available = state == .available
            let requested = !available && state != .deleted &&
                (asked.contains(number) || state == .pending || state == .processing)
            return SeerrSeason(number: number, available: available, requested: requested)
        }.sorted { $0.number < $1.number }
    }

    private static func title(_ o: [String: Any], type: String?, now: Date = Date()) -> SeerrTitle? {
        let movie: Bool
        switch type {
        case "movie": movie = true
        case "tv": movie = false
        default: return nil // people and collections
        }
        let media = o["mediaInfo"] as? [String: Any]
        guard let id = o.int("id"), let name = o.str(movie ? "title" : "name") else { return nil }
        return SeerrTitle(tmdbId: id, isMovie: movie, title: name,
                          year: o.str(movie ? "releaseDate" : "firstAirDate").flatMap { Int($0.prefix(4)) },
                          posterPath: o.str("posterPath"), overview: o.str("overview"),
                          status: .of(media?.int("status")), download: download(media, now: now),
                          rating: o.str("voteAverage").flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil })
    }

    private static func download(_ media: [String: Any]?, now: Date, fourK: Bool = false) -> SeerrDownload? {
        let files = media?.objects(fourK ? "downloadStatus4k" : "downloadStatus") ?? []
        let size = files.reduce(Int64(0)) { $0 + ($1.int64("size") ?? 0) }
        guard size > 0 else { return nil }
        // The last file to finish decides when the title is done. Unknown when any file says nothing.
        let ends = files.map { finishTime($0, now: now) }
        let finishes: Date? = ends.allSatisfy({ $0 != nil }) ? ends.compactMap { $0 }.max() : nil
        return SeerrDownload(sizeBytes: size, leftBytes: files.reduce(Int64(0)) { $0 + ($1.int64("sizeLeft") ?? 0) },
                             finishesAt: finishes)
    }

    private static func finishTime(_ file: [String: Any], now: Date) -> Date? {
        if let text = file.str("estimatedCompletionTime") {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: text) { return d }
            f.formatOptions = [.withInternetDateTime]
            if let d = f.date(from: text) { return d }
        }
        return DownloadEta.parseTimeLeft(file.str("timeLeft")).map { now.addingTimeInterval(TimeInterval($0)) }
    }

    private static func object(_ body: String) -> [String: Any]? {
        guard let data = body.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

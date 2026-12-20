import Foundation

// Seerr (request server) data types. Ported from the Android app (core/media/seerr/*).

/// Where a title stands on the request server. The numbers are the server's own.
enum SeerrStatus: Int, Sendable, Codable {
    case unknown = 1, pending, processing, partiallyAvailable, available, blocklisted, deleted

    /// A value this version does not know reads as `.unknown`.
    static func of(_ code: Int?) -> SeerrStatus { code.flatMap(SeerrStatus.init(rawValue:)) ?? .unknown }
}

/// What is left of a download, summed over its files.
struct SeerrDownload: Sendable, Equatable, Codable {
    let sizeBytes: Int64
    let leftBytes: Int64
    var finishesAt: Date? = nil

    var percent: Int {
        guard sizeBytes > 0 else { return 0 }
        return Int(max(0, min(100, ((sizeBytes - leftBytes) * 100) / sizeBytes)))
    }
}

struct SeerrTitle: Sendable, Equatable, Identifiable {
    let tmdbId: Int
    let isMovie: Bool
    let title: String
    let year: Int?
    let posterPath: String?
    let overview: String?
    let status: SeerrStatus
    let download: SeerrDownload?
    /// TMDB's average vote, for the badge and the Rating sort; nil when nobody has rated it.
    var rating: Double? = nil

    var id: String { requestKey(tmdbId: tmdbId, isMovie: isMovie) }
}

struct SeerrPage: Sendable, Equatable {
    let items: [SeerrTitle]
    let page: Int
    let totalPages: Int
}

/// One season of a show. `requested` covers both waiting and downloading.
struct SeerrSeason: Sendable, Equatable {
    let number: Int
    let available: Bool
    let requested: Bool
    var requestable: Bool { !available && !requested }
}

/// An episode that has not aired yet. `airDate` is the calendar day, as the server gives it.
struct SeerrNextEpisode: Sendable, Equatable {
    let season: Int
    let episode: Int
    let airDate: DayStamp
}

/// A calendar day with no time zone, so "tomorrow" means the same thing everywhere.
struct DayStamp: Sendable, Equatable, Comparable, Hashable {
    let year: Int, month: Int, day: Int

    /// "2026-12-20", or nil for anything else (the server may send a date with a time).
    init?(_ text: String?) {
        guard let t = text?.prefix(10), t.count == 10 else { return nil }
        let p = t.split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        year = y; month = m; day = d
    }

    init(year: Int, month: Int, day: Int) { self.year = year; self.month = month; self.day = day }

    /// The calendar day of `date` in `calendar`.
    init(_ date: Date, calendar: Calendar) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        year = c.year ?? 1970; month = c.month ?? 1; day = c.day ?? 1
    }

    static func < (a: DayStamp, b: DayStamp) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

    /// Whole days from `self` to `other` (positive when `other` is later).
    func days(to other: DayStamp) -> Int {
        func serial(_ s: DayStamp) -> Int {
            // Days from civil (Howard Hinnant), no calendar or time zone involved.
            let y = s.month <= 2 ? s.year - 1 : s.year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let mp = (s.month + 9) % 12
            let doy = (153 * mp + 2) / 5 + s.day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146097 + doe - 719468
        }
        return serial(other) - serial(self)
    }
}

/// A title's own page. `seasons` is empty for a movie.
struct SeerrDetail: Sendable, Equatable {
    let title: SeerrTitle
    let seasons: [SeerrSeason]
    /// The next episode of a show still airing, when the server knows its date.
    var nextEpisode: SeerrNextEpisode? = nil
}

/// One request this person made. `status` is the server's number for the request itself.
struct SeerrRequestItem: Sendable, Equatable {
    let tmdbId: Int
    let isMovie: Bool
    let status: Int
    let media: SeerrStatus
    let download: SeerrDownload?
    /// A show request whose every season has arrived, though the show as a whole has not.
    var seasonsDone: Bool = false
}

func requestKey(tmdbId: Int, isMovie: Bool) -> String { "\(isMovie ? "movie" : "tv"):\(tmdbId)" }

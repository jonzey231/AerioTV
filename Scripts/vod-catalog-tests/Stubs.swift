// The parts of the app the VOD catalog uses, cut down to what it reads.

import Foundation

enum AppCacheDirectory {
    static let url: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vod-catalog-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}

func debugLog(_ message: @autoclosure () -> String) { print("  log: \(message())") }

@MainActor
final class DispatcharrSyncManager {
    static let shared = DispatcharrSyncManager()
    func noteCatalogPageWritten() {}
}

enum VODItemType: Codable { case movie, series, episode }

struct VODMovie: Hashable, Codable {
    let id: String
    let name: String
    let posterURL: URL?
    let backdropURL: URL?
    let rating, plot, genre, releaseDate, duration, cast, director, imdbID, categoryID, categoryName: String
    let streamURL: URL?
    let containerExtension: String
    let serverID: UUID
    var tmdbID = ""
    var addedAt: Date?
}

struct VODSeries: Hashable, Codable { var tmdbID = "" }

struct VODDisplayItem: Hashable, Codable {
    let id, name, rating, releaseYear: String
    let movie: VODMovie?
    let series: VODSeries?
    var categoryName: String? { movie?.categoryName }
    var addedAt: Date? { movie?.addedAt }
    var castText: String { movie?.cast ?? "" }
    var directorText: String { movie?.director ?? "" }
    static func strippingTrailingYears(_ raw: String) -> String { raw }

    init(movie: VODMovie) {
        id = movie.id
        name = movie.name
        rating = movie.rating
        releaseYear = movie.releaseDate
        self.movie = movie
        series = nil
    }
}

struct VODCategory: Codable, Sendable {
    let id: String
    let name: String
    var providerIDs: [Int] = []
}

enum VODLibraryCache {
    struct Snapshot: Sendable {
        var items: [VODDisplayItem]
        var categories: [VODCategory]
        var at: Date
        var remoteCount: Int?
        var remoteNewest: String?
    }
}

enum LibraryMatcher { static func cleanTitle(_ raw: String) -> String { raw } }

enum AlphabetRail {
    static func bucket(for name: String) -> String { String(name.prefix(1)) }
    static func stripQualityPrefix(_ name: String) -> Substring { Substring(name) }
}

enum MoviesSortOrder: String { case titleAZ, titleZA, yearNewest, yearOldest, ratingHigh, recentlyAdded }

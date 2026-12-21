import Foundation

// What any media server offers, in the app's own terms. Plex and Emby fill these. Ported from the Android app (core/media/server/ServerModels.kt).

enum ServerLibraryType: String, Sendable, Codable { case movie, show }

struct ServerLibrary: Sendable, Equatable, Identifiable {
    let key: String
    let title: String
    let type: ServerLibraryType
    var id: String { key }
}

enum ServerItemType: String, Sendable, Codable { case movie, show, episode }

/// A movie, show or episode. `partKey` is the server path of the file to play, present on movies
/// and episodes.
struct ServerItem: Sendable, Equatable, Identifiable {
    /// The server's own key; once a `TaggedSession` has passed it on, the `ServerRef` one.
    var ratingKey: String
    let type: ServerItemType
    let title: String
    let year: Int?
    var thumb: String?
    let summary: String?
    let partKey: String?
    let season: Int?
    let episode: Int?
    var tmdbId: String? = nil
    var durationMs: Int64 = 0
    /// Where this account stopped; 0 when not part way through.
    var viewOffsetMs: Int64 = 0
    var viewCount: Int = 0
    /// When this account last played it, in seconds.
    var lastViewedAt: Int64 = 0
    /// When the server added it, in seconds.
    var addedAt: Int64 = 0
    /// For an episode: the show it belongs to.
    var showKey: String? = nil
    var showTitle: String? = nil
    var showThumb: String? = nil

    var id: String { ratingKey }
}

struct ServerPage: Sendable, Equatable {
    let items: [ServerItem]
    let totalSize: Int
}

/// How a server is currently being reached.
enum ServerRoute: Int, Sendable { case local = 0, remote = 1, relay = 2 }

/// What to do when the player cannot play a title straight from the server.
enum ServerFix: Sendable, Equatable {
    /// Ask the server for a stream this device can play.
    case useTranscode
    /// The server said no; the text tells the person why in plain words.
    case explain(String)
}

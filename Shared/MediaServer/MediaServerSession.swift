import Foundation

/// A signed-in, reachable media server. Library, playback and watch code talks to this and nothing
/// server-specific, so another server type only has to implement it. A title can be on several
/// servers: keep `serverId` with anything that names a server title.
protocol MediaServerSession: Sendable {
    var kind: ServerKind { get }
    var serverId: String { get }
    /// The libraries the person picked; nil means all.
    var libraryKeys: [String]? { get }
    var route: ServerRoute { get }
    var serverHasPass: Bool { get }
    /// The address in use. An image is only ever asked for with this server's sign-in when it is under it.
    var baseURL: String { get }

    func libraries() async -> [ServerLibrary]?
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage?
    func item(_ ratingKey: String) async -> ServerItem?
    func episodes(showKey: String) async -> [ServerItem]?
    func onDeck() async -> [ServerItem]?
    func recentlyAdded(libraryKey: String) async -> [ServerItem]?
    /// The episodes added to a show library, newest first.
    func recentEpisodes(libraryKey: String) async -> [ServerItem]?
    func introMarker(_ ratingKey: String) async -> IntroMarker?
    /// `state` is "playing", "paused" or "stopped".
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool
    /// The movies and shows on the account's favorites, or nil when they could not be read or the
    /// server keeps its watchlist elsewhere (Plex).
    func favorites() async -> [ServerItem]?
    func setFavorite(_ ratingKey: String, on: Bool) async -> Bool

    /// The original file. Send `playbackHeaders` with it.
    func playbackURL(partKey: String) -> URL?
    /// A stream the server prepares, at no more than `maxKbps`.
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL?
    /// Stops the server converting this title, when it is, without ending the playback.
    func endTranscode(_ ratingKey: String) async
    func posterURL(thumb: String, width: Int) -> URL?
    var playbackHeaders: [String: String] { get }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix?
}

extension MediaServerSession {
    func favorites() async -> [ServerItem]? { nil }
    func setFavorite(_ ratingKey: String, on: Bool) async -> Bool { false }
    /// Plex ends a conversion by itself once nothing reads it.
    func endTranscode(_ ratingKey: String) async {}
}

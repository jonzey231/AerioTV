import Foundation

// What only Jellyfin has. What it shares with Emby is in UserServer.swift. Ported from the Android
// app (core/media/jellyfin/JellyfinModels.kt, JellyfinMediaSession.kt).

/// A Quick Connect code waiting to be approved in a Jellyfin app the person is already signed in to.
/// `secret` is what this device asks with; it signs in once approved, so it is never shown or logged.
struct JellyfinCode: Sendable, Equatable, CustomStringConvertible {
    enum State: Sendable, Equatable {
        case waiting, approved
        /// The server no longer knows the code (used, expired, or the server restarted): show a new one.
        case gone
        /// The server did not answer: ask again.
        case unreachable
    }

    let code: String
    let secret: String
    var description: String { "JellyfinCode" }

    /// "482 913": two groups of three are easier to read across a room.
    var shown: String {
        stride(from: 0, to: code.count, by: 3).map { String(code.dropFirst($0).prefix(3)) }.joined(separator: " ")
    }
}

/// `MediaServerSession` for a Jellyfin server signed in as one user. `serverId` is the server's
/// `ServerKind.tag`, which is also the tag of its titles.
struct JellyfinMediaSession: PlaySessionServer {
    let client: JellyfinClient
    let baseURL: String
    let token: String
    let userId: String
    let serverId: String
    let libraryKeys: [String]?
    let route: ServerRoute
    let plays: ServerPlays

    var kind: ServerKind { .jellyfin }
    /// Jellyfin has no paid tier.
    var serverHasPass: Bool { true }

    func libraries() async -> [ServerLibrary]? { await client.libraries(baseURL, token: token, userId: userId) }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? {
        await client.libraryPage(baseURL, token: token, userId: userId, libraryKey: key, start: start, size: size)
    }
    func item(_ ratingKey: String) async -> ServerItem? { await client.item(baseURL, token: token, userId: userId, id: ratingKey) }
    func episodes(showKey: String) async -> [ServerItem]? {
        await client.episodes(baseURL, token: token, userId: userId, showId: showKey)
    }
    func onDeck() async -> [ServerItem]? { await client.onDeck(baseURL, token: token, userId: userId) }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? {
        await client.latest(baseURL, token: token, userId: userId, libraryKey: libraryKey, episodes: false)
    }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? {
        await client.latest(baseURL, token: token, userId: userId, libraryKey: libraryKey, episodes: true)
    }
    func introMarker(_ ratingKey: String) async -> IntroMarker? { await client.introMarker(baseURL, token: token, id: ratingKey) }

    func tell(_ event: ServerPlayEvent, _ ratingKey: String, _ play: ServerPlays.Play, positionMs: Int64, paused: Bool) async -> Bool {
        await client.report(event, baseURL, token: token, id: ratingKey, play: play, positionMs: positionMs, paused: paused)
    }
    func stopEncoding(_ play: ServerPlays.Play) async { await client.stopEncoding(baseURL, token: token, playSessionId: play.id) }

    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool {
        await client.markWatched(baseURL, token: token, userId: userId, id: ratingKey, watched: watched)
    }
    func favorites() async -> [ServerItem]? { await client.favorites(baseURL, token: token, userId: userId) }
    func setFavorite(_ ratingKey: String, on: Bool) async -> Bool {
        await client.setFavorite(baseURL, token: token, userId: userId, id: ratingKey, on: on)
    }

    func playbackURL(partKey: String) -> URL? { URL(string: baseURL + partKey) }
    /// The stream's play session is the one the reports use, so stopping ends the transcode too.
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? {
        client.transcodeURL(baseURL, id: ratingKey, playSessionId: plays.of(ratingKey) { $0.transcoding = true }.id, maxKbps: maxKbps)
    }
    func posterURL(thumb: String, width: Int) -> URL? { client.posterURL(baseURL, thumb: thumb, width: width) }
    var playbackHeaders: [String: String] { client.headers(token: token) }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? {
        ServerPlayback.fixFor(kind, cannotPlayHere: cannotPlayHere, httpStatus: httpStatus, alreadyTranscoding: alreadyTranscoding)
    }
}

import Foundation

/// `MediaServerSession` over Plex.
struct PlexMediaSession: MediaServerSession {
    let client: PlexClient
    let link: PlexLink
    let token: String
    let serverId: String
    let libraryKeys: [String]?

    var kind: ServerKind { .plex }
    var baseURL: String { link.connection.uri }
    var route: ServerRoute { PlexAccess.route(link.connection) }
    var serverHasPass: Bool { link.serverHasPass }

    func libraries() async -> [ServerLibrary]? { await client.libraries(link, token: token) }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? {
        await client.libraryPage(link, token: token, libraryKey: key, start: start, size: size)
    }
    func item(_ ratingKey: String) async -> ServerItem? { await client.item(link, token: token, ratingKey: ratingKey) }
    func episodes(showKey: String) async -> [ServerItem]? { await client.episodes(link, token: token, showKey: showKey) }
    func onDeck() async -> [ServerItem]? { await client.continueWatching(link, token: token) }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? {
        await client.recentlyAdded(link, token: token, libraryKey: libraryKey)
    }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? {
        await client.recentEpisodes(link, token: token, libraryKey: libraryKey)
    }
    func introMarker(_ ratingKey: String) async -> IntroMarker? {
        await client.introMarker(link, token: token, ratingKey: ratingKey)
    }
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        await client.timeline(link, token: token, ratingKey: ratingKey, state: state, positionMs: positionMs, durationMs: durationMs)
    }
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool {
        await client.markWatched(link, token: token, ratingKey: ratingKey, watched: watched)
    }

    func playbackURL(partKey: String) -> URL? { client.playbackURL(link, partKey: partKey) }
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? {
        client.transcodeURL(link, ratingKey: ratingKey, session: sessionId, maxKbps: maxKbps)
    }
    func posterURL(thumb: String, width: Int) -> URL? { client.posterURL(link, thumb: thumb, width: width) }
    var playbackHeaders: [String: String] { client.playbackHeaders(token: token) }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? {
        PlexPlayback.fixFor(cannotPlayHere: cannotPlayHere, httpStatus: httpStatus, route: route, alreadyTranscoding: alreadyTranscoding)
    }
}

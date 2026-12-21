import Foundation

// What Emby's servers and Emby Connect say, in the app's own terms. Ported from the Android app
// (core/media/emby/EmbyModels.kt, EmbyMediaSession.kt). What Jellyfin shares is in UserServer.swift.

/// An Emby Connect code waiting to be entered at emby.media/pin.
struct EmbyPin: Sendable, Equatable {
    let code: String
    let deviceId: String
}

/// An Emby Connect account, signed in by code. Used only to list and join its servers; never kept.
struct EmbyConnectAccount: Sendable, Equatable, CustomStringConvertible {
    let userId: String
    let token: String
    var description: String { "EmbyConnectAccount" }
}

/// A server an Emby Connect account can use. `accessKey` signs in to the server once
/// (`/Connect/Exchange`); `localAddress` is tried before `remoteAddress`.
struct EmbyConnectServer: Sendable, Equatable, Identifiable, CustomStringConvertible {
    let id: String
    let name: String
    let localAddress: String?
    let remoteAddress: String?
    let accessKey: String
    var description: String { "EmbyConnectServer(\(id))" }
}

/// `MediaServerSession` for an Emby server signed in as one user. `serverId` is the server's
/// `ServerKind.tag`, which is also the tag of its titles.
struct EmbyMediaSession: PlaySessionServer {
    let client: EmbyClient
    /// The API root, "<address>/emby".
    let baseURL: String
    let token: String
    let userId: String
    let serverId: String
    let libraryKeys: [String]?
    let route: ServerRoute
    let plays: ServerPlays

    var kind: ServerKind { .emby }
    /// Emby has no paid tier for playing away from home.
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
    func introMarker(_ ratingKey: String) async -> IntroMarker? {
        await client.introMarker(baseURL, token: token, userId: userId, id: ratingKey)
    }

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

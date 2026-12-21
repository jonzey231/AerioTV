import Foundation

// What Emby's servers and Emby Connect say, in the app's own terms. Ported from the Android app
// (core/media/emby/EmbyModels.kt, EmbyPlayback.kt, EmbyMediaSession.kt).

/// What a server says about itself before anyone signs in (`/System/Info/Public`).
struct EmbyServerInfo: Sendable, Equatable {
    let id: String
    let name: String
    let version: String?
    let localAddress: String?
}

/// A user listed on the server's sign-in screen (`/Users/Public`).
struct EmbyServerUser: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let hasPassword: Bool
}

/// A signed-in user: the token the server returned, never the password.
struct EmbySignIn: Sendable, Equatable, CustomStringConvertible {
    let token: String
    let userId: String
    let userName: String
    let serverId: String
    /// Never print the token.
    var description: String { "EmbySignIn(server \(serverId))" }
}

/// A server signed in to: `address` is its base address as the person gave it (with no trailing
/// "/emby"); `id` is Emby's own server id.
struct EmbyServer: Sendable, Equatable {
    let id: String
    let name: String
    let address: String
}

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

/// The `ServerRef` tag of an Emby server's titles.
enum EmbyTag {
    static func of(_ serverId: String) -> String {
        ServerRef.embyPrefix + serverId.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}

enum EmbyPlayback {
    /// `cannotPlayHere` means the player failed on a container, codec or format it cannot decode.
    /// `httpStatus` is the server's answer when there was one (else 0). Nil means the usual
    /// playback error is right. The transcode is tried once.
    static func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? {
        if httpStatus == 401 || httpStatus == 403 {
            return .explain("Emby would not play this title. Check that this account can watch it on this server.")
        }
        if alreadyTranscoding { return nil }
        return cannotPlayHere ? .useTranscode : nil
    }

    /// Whether an address is on the home network. Read from the address alone: a name other than
    /// "localhost" or one ending ".local" is taken as away from home, and nothing is looked up.
    static func route(_ address: String) -> ServerRoute {
        guard let host = EmbyAddress.host(address) else { return .remote }
        if host == "localhost" || host.hasSuffix(".local") { return .local }
        if host.contains(":") {
            guard let first = UInt16(host.prefix { $0 != ":" }, radix: 16) else { return host == "::1" ? .local : .remote }
            return first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80 ? .local : .remote
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], parts[2] != nil, parts[3] != nil else { return .remote }
        let home = a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
        return home ? .local : .remote
    }
}

/// An Emby address as a person types it.
enum EmbyAddress {
    static let defaultPort = 8096

    /// "192.168.1.20" to "http://192.168.1.20:8096", read as Emby's own clients do: no scheme
    /// means http, and no port then means Emby's 8096. Nil for something that is not an address.
    static func normalize(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        func dropSlashes() { while text.hasSuffix("/") { text.removeLast() } }
        dropSlashes()
        if text.lowercased().hasSuffix("/emby") { text.removeLast("/emby".count) }
        dropSlashes()
        guard !text.isEmpty, !text.hasSuffix(":"), !text.contains(where: \.isWhitespace) else { return nil }
        let bare = !text.contains("://")
        guard let c = URLComponents(string: bare ? "http://" + text : text), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = c.host, !host.isEmpty else { return nil }
        let port = c.port ?? (bare ? defaultPort : nil)
        let shown = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(shown)" + (port.map { ":\($0)" } ?? "") + c.percentEncodedPath
    }

    /// The host of an address, lowercased and without brackets.
    static func host(_ address: String) -> String? {
        URLComponents(string: address)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}

/// The titles being played on one Emby server, each with its play session id. The app asks for a
/// session per report, and Emby's play sessions span them, so this is kept beside the sign-in.
final class EmbyPlays: @unchecked Sendable {
    struct Play: Sendable, Equatable {
        let id: String
        var started = false
        var transcoding = false
    }

    private let lock = NSLock()
    private var byKey: [String: Play] = [:]

    /// The title's play, opened on first use; `change` alters it.
    @discardableResult
    func of(_ ratingKey: String, _ change: (inout Play) -> Void = { _ in }) -> Play {
        lock.lock()
        defer { lock.unlock() }
        var play = byKey[ratingKey] ?? Play(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        change(&play)
        byKey[ratingKey] = play
        return play
    }

    func end(_ ratingKey: String) {
        lock.lock()
        defer { lock.unlock() }
        byKey[ratingKey] = nil
    }
}

/// `MediaServerSession` for an Emby server signed in as one user. `serverId` is the server's
/// `EmbyTag`, which is also the tag of its titles.
///
/// The app reports a "playing" or "paused" state every few seconds and "stopped" at the end. Emby
/// wants a start, then progress, then a stop, all under one play session id; this keeps one per
/// title being played and makes the calls.
struct EmbyMediaSession: MediaServerSession {
    let client: EmbyClient
    /// The API root, "<address>/emby".
    let baseURL: String
    let token: String
    let userId: String
    let serverId: String
    let libraryKeys: [String]?
    let route: ServerRoute
    let plays: EmbyPlays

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

    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        let play = plays.of(ratingKey)
        func say(_ event: EmbyClient.PlayEvent, paused: Bool) async -> Bool {
            await client.report(event, baseURL, token: token, id: ratingKey, play: play, positionMs: positionMs, paused: paused)
        }
        guard state == "stopped" else {
            let paused = state == "paused"
            if play.started { return await say(.progress, paused: paused) }
            let ok = await say(.start, paused: paused)
            if ok { plays.of(ratingKey) { $0.started = true } }
            return ok
        }
        // A stop with no start (a report held while the server was away) opens one first, so the
        // server has a play session to close.
        if !play.started, await !say(.start, paused: true) { return false }
        guard await say(.stop, paused: false) else { return false }
        plays.end(ratingKey)
        if play.transcoding { await client.stopEncoding(baseURL, token: token, playSessionId: play.id) }
        return true
    }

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
        EmbyPlayback.fixFor(cannotPlayHere: cannotPlayHere, httpStatus: httpStatus, alreadyTranscoding: alreadyTranscoding)
    }
}

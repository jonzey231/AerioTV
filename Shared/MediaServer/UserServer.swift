import Foundation

// What Emby and Jellyfin share: both have their own users, and Jellyfin grew out of Emby. Each
// kind's own files hold only what differs. Ported from the Android app (core/media/server).

/// What a server says about itself before anyone signs in (`/System/Info/Public`).
struct UserServerInfo: Sendable, Equatable {
    let id: String
    let name: String
    let version: String?
    let localAddress: String?
}

/// A user listed on the server's sign-in screen (`/Users/Public`).
struct ServerUser: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let hasPassword: Bool
}

/// A signed-in user: the token the server returned, never the password.
struct UserSignIn: Sendable, Equatable, CustomStringConvertible {
    let token: String
    let userId: String
    let userName: String
    let serverId: String
    /// Never print the token.
    var description: String { "UserSignIn(server \(serverId))" }
}

/// A server signed in to: `address` is its base address as the person gave it (for Emby
/// with no trailing "/emby"); `id` is the server's own id.
struct UserServer: Sendable, Equatable {
    let id: String
    let name: String
    let address: String
}

/// Playback rules of servers with their own users (Emby, Jellyfin); Plex has its own.
enum ServerPlayback {
    /// `cannotPlayHere` means the player failed on a container, codec or format it cannot decode.
    /// `httpStatus` is the server's answer when there was one (else 0). Nil means the usual
    /// playback error is right. The transcode is tried once.
    static func fixFor(_ kind: ServerKind, cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? {
        if httpStatus == 401 || httpStatus == 403 {
            return .explain("\(kind.label) would not play this title. Check that this account can watch it on this server.")
        }
        if alreadyTranscoding { return nil }
        return cannotPlayHere ? .useTranscode : nil
    }

    /// Whether an address is on the home network. Read from the address alone (`LocalHost`), and
    /// nothing is looked up.
    static func route(_ address: String) -> ServerRoute {
        guard let host = ServerAddress.host(address), !host.isEmpty else { return .remote }
        return LocalHost.isLocal(host) ? .local : .remote
    }
}

/// An address as a person types it, read as Emby's and Jellyfin's own apps do.
extension ServerAddress {
    /// The port both servers use unless told otherwise.
    static let defaultPort = 8096

    /// "192.168.1.20" to "http://192.168.1.20:8096": no scheme means http, and no port then means
    /// 8096. An address on the internet typed without a scheme is https instead, with no port added,
    /// so a password is never sent readable over the internet unless http:// was typed. `root` is
    /// what the server's API adds to its address ("/emby"), which someone may have typed too. Nil for
    /// something that is not an address.
    static func normalize(_ typed: String, root: String = "") -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        func dropSlashes() { while text.hasSuffix("/") { text.removeLast() } }
        dropSlashes()
        if !root.isEmpty, text.lowercased().hasSuffix(root) { text.removeLast(root.count) }
        dropSlashes()
        guard !text.isEmpty, !text.hasSuffix(":"), !text.contains(where: \.isWhitespace) else { return nil }
        let bare = !text.contains("://")
        guard let c = URLComponents(string: bare ? "http://" + text : text), let host = c.host, !host.isEmpty else { return nil }
        let away = bare && !LocalHost.isLocal(host)
        let scheme = away ? "https" : (c.scheme?.lowercased() ?? "")
        guard scheme == "http" || scheme == "https" else { return nil }
        let port = c.port ?? (bare && !away ? defaultPort : nil)
        let shown = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(shown)" + (port.map { ":\($0)" } ?? "") + c.percentEncodedPath
    }

    /// The host of an address, lowercased and without brackets.
    static func host(_ address: String) -> String? {
        URLComponents(string: address)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}

/// The titles being played on one server, each with its play session id. The app asks for a
/// session per report, and play sessions span them, so this is kept beside the sign-in.
final class ServerPlays: @unchecked Sendable {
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

    /// The title's play when the server is converting for it, which it no longer is after this.
    func converted(_ ratingKey: String) -> Play? {
        lock.lock()
        defer { lock.unlock() }
        guard let play = byKey[ratingKey], play.transcoding else { return nil }
        byKey[ratingKey]?.transcoding = false
        return play
    }

    func end(_ ratingKey: String) {
        lock.lock()
        defer { lock.unlock() }
        byKey[ratingKey] = nil
    }
}

/// What is said about a title being played, and where it is said.
enum ServerPlayEvent: String, Sendable {
    /// The server opens a play session.
    case start = "/Sessions/Playing"
    case progress = "/Sessions/Playing/Progress"
    /// The server keeps the position as the resume point.
    case stop = "/Sessions/Playing/Stopped"
}

/// A server that wants a start, then progress, then a stop, all under one play session id. The app
/// reports a "playing" or "paused" state every few seconds and "stopped" at the end; this keeps one
/// play session per title being played and makes the calls.
protocol PlaySessionServer: MediaServerSession {
    var plays: ServerPlays { get }
    func tell(_ event: ServerPlayEvent, _ ratingKey: String, _ play: ServerPlays.Play, positionMs: Int64, paused: Bool) async -> Bool
    /// Stops the server converting for `play`.
    func stopEncoding(_ play: ServerPlays.Play) async
}

extension PlaySessionServer {
    func endTranscode(_ ratingKey: String) async {
        if let play = plays.converted(ratingKey) { await stopEncoding(play) }
    }

    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        let play = plays.of(ratingKey)
        func say(_ event: ServerPlayEvent, paused: Bool) async -> Bool {
            await tell(event, ratingKey, play, positionMs: positionMs, paused: paused)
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
        if play.transcoding { await stopEncoding(play) }
        return true
    }
}

/// What signing in needs of a server with its own users.
protocol UserServerClient: Sendable {
    /// What the server's API adds to its address: "/emby", or nothing.
    static var root: String { get }
    /// What the server says about itself, before anyone signs in. Also the reachability probe.
    func serverInfo(_ address: String) async -> UserServerInfo?
    /// The users the server shows on its sign-in screen; nil when it did not answer.
    func publicUsers(_ address: String) async -> [ServerUser]?
    /// Signs in with a name and password. The password is sent once and never kept.
    func signIn(_ address: String, userName: String, password: String) async -> UserSignIn?
}

extension UserServerClient {
    /// The server at an address the person typed. Nil when nothing there answers as such a server.
    func server(at typed: String) async -> UserServer? {
        guard let address = ServerAddress.normalize(typed, root: Self.root), let info = await serverInfo(address) else { return nil }
        return UserServer(id: info.id, name: info.name, address: address)
    }
}

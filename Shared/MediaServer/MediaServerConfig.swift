import Foundation

/// A server with its own users that is signed in to. The token and address are in the Keychain.
struct ServerAccount: Equatable, Sendable {
    var serverId: String? = nil
    var serverName: String? = nil
    var userId: String? = nil
    var userName: String? = nil
    /// Library keys to show; nil means all of the server's libraries.
    var libraries: [String]? = nil
    /// Unix seconds of the last change to the sign-in made here. 0 = never signed in to.
    var changedAt: Int64 = 0

    var connected: Bool { serverId != nil && userId != nil }
}

/// What this device remembers about the media servers. Sign-ins are not here: they live in the
/// Keychain (`MediaServerSecrets`). Foundation only.
struct MediaServerConfig: Codable, Equatable {
    var plexAccountName: String? = nil
    var plexAccountHasPass = false
    var plexServerId: String? = nil
    var plexServerName: String? = nil
    var plexConnections: [PlexConnection] = []
    /// Library keys to show; nil means all of the server's libraries.
    var plexLibraries: [String]? = nil
    /// Unix seconds of the last change made here, for the shared setup. 0 = set up before this.
    var plexChangedAt: Int64 = 0

    /// The sign-ins to servers with their own users, by kind; read with `config[.emby]`.
    private var accounts: [ServerKind: ServerAccount] = [:]

    var seerrURL: String? = nil
    /// The kind of server account the request server was signed in to with; nil means Plex.
    var seerrKind: String? = nil
    /// Optional address on the home network, tried first. Per device; never shared.
    var seerrHomeURL: String? = nil
    var seerrChangedAt: Int64 = 0

    /// "Notify Me When Ready" and playlist reporting are per device, as on Android.
    var notifyReady = true
    var playlistWatch = true

    var plexConnected: Bool { plexServerId != nil }
    var seerrConnected: Bool { seerrURL != nil }
    /// The request server was signed in to with the account of this kind of server.
    func seerrVia(_ kind: ServerKind) -> Bool { seerrURL != nil && (seerrKind ?? ServerKind.plex.label) == kind.label }
    /// No kind is one connected before kinds were kept, which is Plex's.
    var seerrViaPlex: Bool { seerrVia(.plex) }

    /// Signed out of Plex. Other servers and the request server are left as they are.
    mutating func clearPlex() {
        plexAccountName = nil
        plexAccountHasPass = false
        plexServerId = nil
        plexServerName = nil
        plexConnections = []
        plexLibraries = nil
        plexChangedAt = 0
    }

    /// The sign-in to the server of `kind`; an empty one when there is none.
    subscript(_ kind: ServerKind) -> ServerAccount {
        get { accounts[kind] ?? ServerAccount() }
        set { accounts[kind] = newValue == ServerAccount() ? nil : newValue }
    }
}

extension MediaServerConfig {
    /// Every field is optional on the way in, so a config saved before a field existed still reads
    /// (the synthesized decoder would throw on the missing key and the setup would look gone).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MediaServerConfig()
        plexAccountName = try c.decodeIfPresent(String.self, forKey: .plexAccountName)
        plexAccountHasPass = try c.decodeIfPresent(Bool.self, forKey: .plexAccountHasPass) ?? d.plexAccountHasPass
        plexServerId = try c.decodeIfPresent(String.self, forKey: .plexServerId)
        plexServerName = try c.decodeIfPresent(String.self, forKey: .plexServerName)
        plexConnections = try c.decodeIfPresent([PlexConnection].self, forKey: .plexConnections) ?? d.plexConnections
        plexLibraries = try c.decodeIfPresent([String].self, forKey: .plexLibraries)
        plexChangedAt = try c.decodeIfPresent(Int64.self, forKey: .plexChangedAt) ?? d.plexChangedAt
        seerrURL = try c.decodeIfPresent(String.self, forKey: .seerrURL)
        seerrKind = try c.decodeIfPresent(String.self, forKey: .seerrKind)
        seerrHomeURL = try c.decodeIfPresent(String.self, forKey: .seerrHomeURL)
        seerrChangedAt = try c.decodeIfPresent(Int64.self, forKey: .seerrChangedAt) ?? d.seerrChangedAt
        notifyReady = try c.decodeIfPresent(Bool.self, forKey: .notifyReady) ?? d.notifyReady
        playlistWatch = try c.decodeIfPresent(Bool.self, forKey: .playlistWatch) ?? d.playlistWatch
        // Beside the rest under names of their own ("embyServerId"), as they always were.
        let own = try decoder.container(keyedBy: AccountKey.self)
        for kind in ServerKind.userKinds {
            self[kind] = ServerAccount(
                serverId: try own.decodeIfPresent(String.self, forKey: AccountKey(kind, .serverId)),
                serverName: try own.decodeIfPresent(String.self, forKey: AccountKey(kind, .serverName)),
                userId: try own.decodeIfPresent(String.self, forKey: AccountKey(kind, .userId)),
                userName: try own.decodeIfPresent(String.self, forKey: AccountKey(kind, .userName)),
                libraries: try own.decodeIfPresent([String].self, forKey: AccountKey(kind, .libraries)),
                changedAt: try own.decodeIfPresent(Int64.self, forKey: AccountKey(kind, .changedAt)) ?? 0)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(plexAccountName, forKey: .plexAccountName)
        try c.encode(plexAccountHasPass, forKey: .plexAccountHasPass)
        try c.encodeIfPresent(plexServerId, forKey: .plexServerId)
        try c.encodeIfPresent(plexServerName, forKey: .plexServerName)
        try c.encode(plexConnections, forKey: .plexConnections)
        try c.encodeIfPresent(plexLibraries, forKey: .plexLibraries)
        try c.encode(plexChangedAt, forKey: .plexChangedAt)
        try c.encodeIfPresent(seerrURL, forKey: .seerrURL)
        try c.encodeIfPresent(seerrKind, forKey: .seerrKind)
        try c.encodeIfPresent(seerrHomeURL, forKey: .seerrHomeURL)
        try c.encode(seerrChangedAt, forKey: .seerrChangedAt)
        try c.encode(notifyReady, forKey: .notifyReady)
        try c.encode(playlistWatch, forKey: .playlistWatch)
        var own = encoder.container(keyedBy: AccountKey.self)
        for (kind, account) in accounts {
            try own.encodeIfPresent(account.serverId, forKey: AccountKey(kind, .serverId))
            try own.encodeIfPresent(account.serverName, forKey: AccountKey(kind, .serverName))
            try own.encodeIfPresent(account.userId, forKey: AccountKey(kind, .userId))
            try own.encodeIfPresent(account.userName, forKey: AccountKey(kind, .userName))
            try own.encodeIfPresent(account.libraries, forKey: AccountKey(kind, .libraries))
            try own.encode(account.changedAt, forKey: AccountKey(kind, .changedAt))
        }
    }

    private enum CodingKeys: String, CodingKey {
        case plexAccountName, plexAccountHasPass, plexServerId, plexServerName, plexConnections, plexLibraries, plexChangedAt
        case seerrURL, seerrKind, seerrHomeURL, seerrChangedAt, notifyReady, playlistWatch
    }

    /// One field of one server's sign-in: "embyServerId", "jellyfinChangedAt".
    private struct AccountKey: CodingKey {
        enum Field: String {
            case serverId = "ServerId", serverName = "ServerName", userId = "UserId", userName = "UserName"
            case libraries = "Libraries", changedAt = "ChangedAt"
        }
        let stringValue: String
        var intValue: Int? { nil }
        init(_ kind: ServerKind, _ field: Field) { stringValue = kind.id + field.rawValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// Plain-text copy shown for the Media Server settings row.
enum MediaServerCopy {
    /// What is connected: "Plex", "Emby and Seerr", "Plex, Emby, Jellyfin and Seerr".
    static func subtitle(_ servers: Set<ServerKind>, seerr: Bool) -> String {
        let names = ServerKind.allCases.filter { servers.contains($0) }.map(\.label) + (seerr ? ["Seerr"] : [])
        return list(names) ?? "Not connected"
    }

    /// "Plex", "Plex and Emby", "Plex, Emby and Jellyfin"; nil for none.
    private static func list(_ names: [String]) -> String? {
        guard let last = names.last else { return nil }
        return names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Shown with Retry for the servers, by tag, whose `what` ("titles", "episodes") is missing;
    /// nil when every one answered.
    static func noAnswer(_ tags: [String], _ what: String) -> String? {
        list(tags.map { ServerRef.label(of: ServerRef.global(tag: $0, "")) }).map {
            "\($0) did not answer, so \(tags.count == 1 ? "its" : "their") \(what) could not be shown."
        }
    }

    /// Under the request server's rows. `via` is the server whose password signs in, nil with Plex.
    static func seerrFooter(via: ServerKind?) -> String {
        let how = via.map { "Signs in with your \($0.label) account; asks for its password once and never keeps it." }
            ?? "Signs in with your Plex account."
        return "Find and request movies and shows. \(how) At home, the home network address is tried first."
    }

    /// The setting that gives each profile its own sign-ins, and its note. It names Plex until
    /// another server is connected, whose sign-in it covers too.
    static func ownAccounts(on: Bool, others: Bool) -> (title: String, note: String) {
        guard others else {
            return ("Separate Plex account for each profile",
                    on ? "Each profile signs in to Plex on its own, with its own watch history." : "All profiles use the same Plex sign-in.")
        }
        return ("Separate media server account for each profile",
                on ? "Each profile signs in to your media servers on its own, with its own watch history."
                   : "All profiles use the same media server sign-ins.")
    }

    /// The library page with nothing to show, and the search field over it.
    static var nothingHere: String {
        ServerNaming.isSeveral ? "Nothing from your media servers is shown here. Check which libraries are chosen in Settings, Media Server."
            : "Nothing from \(ServerNaming.name) is shown here. Check which libraries are chosen in Settings, Media Server."
    }
    static func search(movies: Bool) -> String {
        if ServerNaming.isSeveral { return movies ? "Search Movies" : "Search TV Shows" }
        return "Search \(ServerNaming.name) \(movies ? "Movies" : "Shows")"
    }
}

/// Keychain names. Each is one secret; the account token and the per-server token differ.
/// Whose media server sign-in is in use. Off, every AerioTV profile shares the default profile's.
/// On, each other profile has its own, under its own keys; the default profile keeps the keys it
/// always had, so turning this on moves nothing. Ported from the Android app (core/media/MediaScope.kt).
enum MediaScope {
    static func suffix(perProfile: Bool, token: String) -> String {
        perProfile && !token.isEmpty ? "@prof:\(token)" : ""
    }
}

enum MediaServerSecretKey {
    static let plexAccount = "mediaserver.plex.account"
    static let plexServer = "mediaserver.plex.server"
    static let seerrSession = "mediaserver.seerr.session"
    /// The token and address of a server with its own users.
    static func token(_ kind: ServerKind) -> String { "mediaserver.\(kind.id).token" }
    static func address(_ kind: ServerKind) -> String { "mediaserver.\(kind.id).address" }
}

/// Which libraries of a server are shown.
enum LibraryChoice {
    /// The choice after turning one library on or off. Everything chosen is stored as nil, "all",
    /// so a library added later shows up by itself.
    static func toggled(_ key: String, on: Bool, chosen: [String]?, all: [String]) -> [String]? {
        var keys = Set(chosen ?? all)
        if on { keys.insert(key) } else { keys.remove(key) }
        return keys == Set(all) ? nil : keys.sorted()
    }
}

import Foundation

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

    var embyServerId: String? = nil
    var embyServerName: String? = nil
    var embyUserId: String? = nil
    var embyUserName: String? = nil
    /// Library keys to show; nil means all of the server's libraries.
    var embyLibraries: [String]? = nil
    /// Unix seconds of the last change to the Emby sign-in made here. 0 = never signed in to.
    var embyChangedAt: Int64 = 0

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
    var embyConnected: Bool { embyServerId != nil && embyUserId != nil }
    var seerrConnected: Bool { seerrURL != nil }
    /// The request server was signed in to with the Emby account.
    var seerrViaEmby: Bool { seerrURL != nil && seerrKind == ServerKind.emby.label }
    /// No kind is one connected before kinds were kept, which is Plex's.
    var seerrViaPlex: Bool { seerrURL != nil && (seerrKind ?? ServerKind.plex.label) == ServerKind.plex.label }

    /// Signed out of Plex. Emby and the request server are left as they are.
    mutating func clearPlex() {
        plexAccountName = nil
        plexAccountHasPass = false
        plexServerId = nil
        plexServerName = nil
        plexConnections = []
        plexLibraries = nil
        plexChangedAt = 0
    }

    mutating func clearEmby() {
        embyServerId = nil
        embyServerName = nil
        embyUserId = nil
        embyUserName = nil
        embyLibraries = nil
        embyChangedAt = 0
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
        embyServerId = try c.decodeIfPresent(String.self, forKey: .embyServerId)
        embyServerName = try c.decodeIfPresent(String.self, forKey: .embyServerName)
        embyUserId = try c.decodeIfPresent(String.self, forKey: .embyUserId)
        embyUserName = try c.decodeIfPresent(String.self, forKey: .embyUserName)
        embyLibraries = try c.decodeIfPresent([String].self, forKey: .embyLibraries)
        embyChangedAt = try c.decodeIfPresent(Int64.self, forKey: .embyChangedAt) ?? d.embyChangedAt
        seerrURL = try c.decodeIfPresent(String.self, forKey: .seerrURL)
        seerrKind = try c.decodeIfPresent(String.self, forKey: .seerrKind)
        seerrHomeURL = try c.decodeIfPresent(String.self, forKey: .seerrHomeURL)
        seerrChangedAt = try c.decodeIfPresent(Int64.self, forKey: .seerrChangedAt) ?? d.seerrChangedAt
        notifyReady = try c.decodeIfPresent(Bool.self, forKey: .notifyReady) ?? d.notifyReady
        playlistWatch = try c.decodeIfPresent(Bool.self, forKey: .playlistWatch) ?? d.playlistWatch
    }
}

/// Plain-text copy shown for the Media Server settings row.
enum MediaServerCopy {
    /// What is connected: "Plex", "Emby and Seerr", "Plex, Emby and Seerr".
    static func subtitle(plex: Bool, emby: Bool = false, seerr: Bool) -> String {
        let names = [plex ? "Plex" : nil, emby ? "Emby" : nil, seerr ? "Seerr" : nil].compactMap { $0 }
        guard let last = names.last else { return "Not connected" }
        return names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    }

    static let seerrFooter = "Find and request movies and shows. Signs in with your Plex account. At home, the home network address is tried first."
    static let seerrFooterEmby = "Find and request movies and shows. Signs in with your Emby account; asks for its password once and never keeps it. At home, the home network address is tried first."

    /// Why a request server refused an Emby sign-in, from the `mediaServerType` it reports (1 Plex,
    /// 2 Jellyfin, 3 Emby, 4 not set up; nil from one that has no such sign-in, as Overseerr).
    static func seerrRefusedEmby(mediaServerType: Int?) -> String {
        switch mediaServerType {
        case 3: return "The server did not accept this Emby account."
        case 1: return "This request server uses Plex. Sign in to Plex to use it."
        case 2: return "This request server uses Jellyfin, not Emby."
        case 4: return "Finish setting up the request server first."
        default: return "This request server cannot sign in with Emby. It needs Seerr or Jellyseerr."
        }
    }

    /// The setting that gives each profile its own sign-ins, and its note. It names Plex until Emby
    /// is connected, whose sign-in it covers too.
    static func ownAccounts(on: Bool, emby: Bool) -> (title: String, note: String) {
        guard emby else {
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
    static let embyToken = "mediaserver.emby.token"
    static let embyAddress = "mediaserver.emby.address"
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

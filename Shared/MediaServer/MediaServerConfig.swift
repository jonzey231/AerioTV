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

    var seerrURL: String? = nil
    /// Optional address on the home network, tried first. Per device; never shared.
    var seerrHomeURL: String? = nil
    var seerrChangedAt: Int64 = 0

    /// "Notify Me When Ready" and playlist reporting are per device, as on Android.
    var notifyReady = true
    var playlistWatch = true

    var plexConnected: Bool { plexServerId != nil }
    var seerrConnected: Bool { seerrURL != nil }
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
        seerrHomeURL = try c.decodeIfPresent(String.self, forKey: .seerrHomeURL)
        seerrChangedAt = try c.decodeIfPresent(Int64.self, forKey: .seerrChangedAt) ?? d.seerrChangedAt
        notifyReady = try c.decodeIfPresent(Bool.self, forKey: .notifyReady) ?? d.notifyReady
        playlistWatch = try c.decodeIfPresent(Bool.self, forKey: .playlistWatch) ?? d.playlistWatch
    }
}

/// Plain-text copy shown for the Media Server settings row.
enum MediaServerCopy {
    static func subtitle(plex: Bool, seerr: Bool) -> String {
        switch (plex, seerr) {
        case (true, true): return "Plex and Seerr"
        case (true, false): return "Plex"
        case (false, true): return "Seerr"
        default: return "Not connected"
        }
    }

    static let seerrFooter = "Find and request movies and shows. Signs in with your Plex account. At home, the home network address is tried first."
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
}

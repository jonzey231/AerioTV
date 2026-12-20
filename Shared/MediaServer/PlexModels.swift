import Foundation

// Plex data types. Foundation only, so Scripts/media-server-tests compiles them with swiftc.
// Ported from the Android app (core/media/plex/PlexModels.kt, PlexAccess.kt).

/// A sign-in code to enter at plex.tv/link.
struct PlexPin: Sendable, Equatable {
    let id: Int64
    let code: String
}

struct PlexAccount: Sendable, Equatable {
    let name: String
    let subscriptionActive: Bool
}

/// One address a server can be reached at.
struct PlexConnection: Sendable, Equatable, Codable {
    let uri: String
    let local: Bool
    let relay: Bool
}

/// A server visible to the account. `accessToken` is specific to this server.
struct PlexServer: Sendable, Equatable {
    let id: String
    let name: String
    let owned: Bool
    let accessToken: String
    let connections: [PlexConnection]
}

/// Decisions about reaching a server and what it will allow.
enum PlexAccess {
    static func route(_ connection: PlexConnection) -> ServerRoute {
        if connection.relay { return .relay }
        if connection.local { return .local }
        return .remote
    }

    /// Best first: home network, then direct over the internet, then Plex's relay. Within a kind,
    /// https before http.
    static func preferred(_ connections: [PlexConnection]) -> [PlexConnection] {
        connections.enumerated().sorted { a, b in
            let ra = route(a.element).rawValue, rb = route(b.element).rawValue
            if ra != rb { return ra < rb }
            let sa = a.element.uri.hasPrefix("https://"), sb = b.element.uri.hasPrefix("https://")
            if sa != sb { return sa }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// What to tell the user about watching away from home. Plex decides at play time; this is
    /// advice only and never blocks playback.
    static func awayFromHomeNote(serverHasPass: Bool, accountHasPass: Bool) -> String {
        if serverHasPass { return "Watching away from home is included with this server's Plex Pass." }
        if accountHasPass { return "Watching away from home should work with your Plex subscription." }
        return "Watching away from home needs a Plex Pass or Remote Watch Pass. Watching at home works."
    }

    static func routeLabel(_ route: ServerRoute) -> String {
        switch route {
        case .local: return "Home network"
        case .remote: return "Over the internet"
        case .relay: return "Plex relay (lower quality)"
        }
    }
}

/// One title on the account's Plex watchlist. `discoverKey` is the id Plex's catalog uses for it
/// (not the id a server uses), which is what adding and removing take.
struct PlexWatch: Sendable, Equatable {
    let discoverKey: String
    let isMovie: Bool
    let title: String
    let year: Int?
    let tmdbId: String?
}

/// Picks the catalog entry that is the same title as one the app holds.
enum PlexWatchMatch {
    static func pick(_ results: [PlexWatch], title: String, year: Int?, isMovie: Bool, tmdbId: String?) -> PlexWatch? {
        let kind = results.filter { $0.isMovie == isMovie }
        if let tmdbId, let hit = kind.first(where: { $0.tmdbId == tmdbId }) { return hit }
        let name = norm(title)
        return kind.first { norm($0.title) == name && ($0.year == nil || year == nil || $0.year == year) }
    }

    private static func norm(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
}

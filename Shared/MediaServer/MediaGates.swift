import Foundation

/// Who may see a request prompt: a Request or "Get on Plex" button, My Requests, the request
/// server's rows, its search results and its studios and networks. One rule for all of them.
enum RequestAccess {
    /// A request server is set up and the profile is not a child's.
    static func allowed(requestServer: Bool, isChild: Bool) -> Bool { requestServer && !isChild }
}

/// When the request server is asked again, and when that stops.
enum RequestPolling {
    /// A title the request server calls available but the media server does not show yet is
    /// checked this many times, then left until something else changes it.
    static let maxNotOnServerChecks = 20

    /// Counts each check that still found a title "not on server yet". A title in any other state
    /// drops out, so it starts again from nothing if it comes back.
    static func count(_ counts: [String: Int], requests: [OpenRequest]) -> [String: Int] {
        var out: [String: Int] = [:]
        for r in requests where r.state == .notOnServerYet && out[r.title.key] == nil {
            out[r.title.key] = (counts[r.title.key] ?? 0) + 1
        }
        return out
    }

    /// What is still worth checking: the waited-for titles, less those checked enough times.
    static func polled(waiting: Set<String>, counts: [String: Int]) -> Set<String> {
        waiting.filter { (counts[$0] ?? 0) < maxNotOnServerChecks }
    }

    /// Background reads of the media server and the request server never run during playback.
    static func mayRun(playing: Bool) -> Bool { !playing }
}

/// When the titles only a media server has are listed among the playlist's own.
enum ServerTiles {
    /// Asked for only with a server set up, views up, and the playlist's catalog known: until then
    /// every title would look like one only the server has.
    static func wanted(serverConnected: Bool, hasViews: Bool, catalog: String?) -> Bool {
        serverConnected && hasViews && catalog != nil
    }

    /// They join once the list on screen is the current catalog's: alone they would fill the grid,
    /// and the playlist's titles would then replace them on screen. They carry no genre and are
    /// never hidden, so a filtered list has none.
    static func join(filtered: Bool, listed: String?, catalog: String?) -> Bool {
        !filtered && listed != nil && listed == catalog
    }
}

/// The holiday shortcut beside the views is that holiday's switch: off it opens Library filtered
/// to the holiday, on (the holiday is the filter) it fills in, shows a cross, and clears the
/// filter. It stays on screen either way, so focus on tvOS is never left without a button.
enum SeasonShortcut {
    static func isOn<Collection: Equatable>(season: Collection?, active: Collection?) -> Bool {
        season != nil && season == active
    }

    /// The arrow that opens the holiday, or the cross that clears it.
    static func mark(on: Bool) -> String { on ? "\u{00D7}" : "\u{2192}" }
}

/// The words on a play button: each one says where it plays from.
enum PlaySourceLabel {
    /// A Continue Watching entry from the media server: "Resume from Plex" for a movie part
    /// watched, "Resume S1 E2 from Plex" for an episode.
    static func resume(server: String, positionMs: Int64, season: Int? = nil, episode: Int? = nil) -> String {
        let verb = positionMs > 0 ? "Resume" : "Play"
        if let season, let episode { return "\(verb) S\(season) E\(episode) from \(server)" }
        return "\(verb) from \(server)"
    }
}

/// What a Continue Watching entry's actions say. With a media server or request server set up
/// (`named`) each one says where it plays from; without one there is only the playlist to name.
enum ContinueLabels {
    /// `server` is the name of the server it plays from; nil for the playlist's own copy.
    static func play(server: String?, resuming: Bool, named: Bool) -> String {
        let verb = resuming ? "Resume" : "Play"
        if let server { return "\(verb) from \(server)" }
        return named ? "\(verb) from Playlist" : verb
    }

    /// The start-over action, named the same way.
    static func fromBeginning(server: String?, named: Bool) -> String {
        if let server { return "Play from Beginning on \(server)" }
        return named ? "Play from Beginning in Playlist" : "Play from Beginning"
    }
}

//
//  SettingsSearchIndex.swift
//  Aerio
//
//  Settings search, pure: a hand-maintained index of every Settings row
//  (title, synonyms, the page it lives on, the platforms that show it) and
//  the matching and ranking rules. Android and Roku keep the same index
//  shape and the same ranking (SettingsSearchIndex.kt / .brs).
//
//  Keep it in step with the pages: a row added to, renamed on, or removed
//  from a Settings page is added, renamed, or removed here too. Titles are
//  the row's own words so a result reads exactly like the row it opens.
//
//  Pure: Foundation only (plus SettingsDestination, itself Foundation only).
//  Tested by Scripts/settings-tests.
//

import Foundation

/// Which device classes show a row.
struct SettingsSearchPlatforms: OptionSet, Sendable, Hashable {
    let rawValue: Int
    static let tv = SettingsSearchPlatforms(rawValue: 1 << 0)
    /// iPhone and iPad.
    static let mobile = SettingsSearchPlatforms(rawValue: 1 << 1)
    static let all: SettingsSearchPlatforms = [.tv, .mobile]

    /// The class this build runs on.
    static var current: SettingsSearchPlatforms {
        #if os(tvOS)
        return .tv
        #else
        return .mobile
        #endif
    }
}

struct SettingsSearchEntry: Identifiable, Sendable, Hashable {
    let title: String
    let page: SettingsDestination
    var keywords: [String] = []
    var platforms: SettingsSearchPlatforms = .all
    /// The page itself (its rail / root row), not a row on it.
    var isPage: Bool = false

    var id: String { "\(page.rawValue)|\(title)" }
    var pageName: String { SettingsSearchIndex.pageName(page) }
}

enum SettingsSearchIndex {

    /// The page's title as the Settings root and the rail show it.
    static func pageName(_ d: SettingsDestination) -> String {
        switch d {
        case .playlists: return "Playlists"
        case .liveTV: return "Live TV"
        case .player: return "Player"
        case .moviesTV: return "Movies & TV Shows"
        case .dvr: return "DVR"
        case .appearance: return "Appearance"
        case .general: return "General"
        case .recommended: return "Recommended Settings"
        case .remoteControl: return "Remote Control"
        case .sync: return "Sync"
        case .syncCategories: return "Sync Categories"
        case .developer: return "Developer"
        case .about: return "About"
        case .manageProfiles: return "Manage Profiles"
        case .search: return "Search Settings"
        }
    }

    private static func e(_ title: String, _ page: SettingsDestination, _ keywords: [String] = [],
                          _ platforms: SettingsSearchPlatforms = .all) -> SettingsSearchEntry {
        SettingsSearchEntry(title: title, page: page, keywords: keywords, platforms: platforms)
    }

    private static func pageEntry(_ page: SettingsDestination, _ keywords: [String] = [],
                                  _ platforms: SettingsSearchPlatforms = .all) -> SettingsSearchEntry {
        SettingsSearchEntry(title: pageName(page), page: page, keywords: keywords,
                            platforms: platforms, isPage: true)
    }

    static let entries: [SettingsSearchEntry] = [
        // Pages
        pageEntry(.playlists, ["servers", "sources", "m3u", "xtream", "dispatcharr"]),
        pageEntry(.liveTV, ["guide", "epg", "channels"]),
        pageEntry(.player, ["playback", "video"]),
        pageEntry(.moviesTV, ["vod", "movies", "series", "shows"]),
        pageEntry(.dvr, ["recordings", "record"]),
        pageEntry(.appearance, ["theme", "look", "display"]),
        pageEntry(.general, ["startup", "network"]),
        pageEntry(.recommended, ["recommend", "suggest", "optimize", "tune", "device", "tv"]),
        pageEntry(.remoteControl, ["siri remote", "buttons"], .tv),
        pageEntry(.sync, ["icloud", "dispatcharr", "backup"]),
        pageEntry(.syncCategories, ["what syncs", "icloud"]),
        pageEntry(.developer, ["debug", "logs", "diagnostics"]),
        pageEntry(.about, ["version", "info"]),

        // Playlists
        e("Add Playlist", .playlists, ["server", "add source", "m3u", "xtream", "dispatcharr"]),
        e("Set Up a TV", .playlists, ["apple tv", "send to tv", "handoff"], .mobile),

        // Live TV
        e("Show Channel Logos", .liveTV, ["icons"]),
        e("Show Channel Numbers", .liveTV),
        e("Show Channel Names", .liveTV),
        e("Show Program Subtitles", .liveTV, ["episode titles"]),
        e("Rounded Guide Logos", .liveTV, ["corners"]),
        e("Guide Style", .liveTV, ["classic", "broadcast", "look"]),
        e("Guide Colors", .liveTV, ["palette"]),
        e("Rounded Program Cells", .liveTV, ["corners"]),
        e("Program Info Button", .liveTV, ["details", "info"]),
        e("Rounded List Logos and Artwork", .liveTV, ["corners"]),
        e("Default Live TV View", .liveTV, ["guide", "list", "grid"]),
        e("Guide Layout", .liveTV, ["basic", "channel preview"], .tv),
        e("Group Selection", .liveTV, ["groups", "categories", "sidebar", "pills"]),
        e("Swipe from Left Edge Opens Sidebar", .liveTV, ["gesture", "groups"], .mobile),
        e("Show Program Badges", .liveTV, ["live", "new", "season", "episode", "pills"]),
        e("Badge Types", .liveTV, ["live", "new", "pills"]),
        e("Clear Recently Watched", .liveTV, ["recents", "history"]),
        e("Display Scale", .liveTV, ["zoom", "size", "guide scale", "list scale"]),
        e("Logo Size", .liveTV, ["icons"]),
        e("Color Programs by Category", .liveTV, ["category colors", "sports", "movies", "news"]),
        e("Tint Channel Cards", .liveTV, ["gradient", "color"]),
        e("Reset Colors to Defaults", .liveTV, ["category colors"], .mobile),

        // Player
        e("Pop Up Info Card on Channel Change", .player, ["info card", "banner", "osd"]),
        e("Info Card", .player, ["on-screen display", "osd", "logo", "program"]),
        e("Pause & Rewind Live TV", .player, ["live rewind", "timeshift", "dvr"]),
        e("Rewind Up To", .player, ["live rewind", "depth", "timeshift"]),
        e("Keep Recent Channels Live", .player, ["live rewind", "background", "buffer"]),
        e("Channels to Keep", .player, ["live rewind"]),
        e("Radio Mode by Default", .player, ["audio only", "radio"]),
        e("Skip Back", .player, ["skip interval", "rewind", "seconds"]),
        e("Skip Forward", .player, ["skip interval", "seconds"]),
        e("Stream Buffer", .player, ["latency", "jitter", "stutter", "delay"]),
        e("Buffer Size", .player, ["caching", "stutter", "buffering"]),
        e("Auto-Recover Frozen Streams", .player, ["freeze", "reload", "stall"]),
        e("AirPlay Audio", .player, ["surround", "passthrough", "stereo", "roku", "ac-3"], .mobile),
        e("Up / Down Channel Change", .player, ["channel flip", "swipe", "d-pad"]),
        e("Skip Without Controls", .player, ["left", "right"], .tv),
        e("Edge Slide for Brightness", .player, ["gesture"], .mobile),
        e("Edge Slide for Volume", .player, ["gesture"], .mobile),
        e("Audio Focus Indicator", .player, ["multiview"]),
        e("Padding Between Tiles", .player, ["multiview", "gap"]),
        e("Tile Corners", .player, ["multiview", "rounded"]),
        e("Show Channel Logos", .player, ["multiview", "tile logos"]),
        e("Logo Position", .player, ["multiview"]),
        e("Show Subtitles", .player, ["multiview", "picker"]),
        e("Show Descriptions", .player, ["multiview", "picker"]),

        // Movies & TV Shows
        e("Refresh Library", .moviesTV, ["vod", "rescan", "update"]),
        e("Use TMDB for Movies and TV Shows", .moviesTV, ["the movie database", "posters", "artwork", "metadata"]),
        e("Display Scale", .moviesTV, ["zoom", "poster size"]),

        // DVR
        e("Start Early (Pre-Roll)", .dvr, ["padding", "buffer", "recording"]),
        e("End Late (Post-Roll)", .dvr, ["padding", "buffer", "recording", "sports"]),
        e("Default Destination", .dvr, ["server", "local", "recording destination"]),
        e("Maximum", .dvr, ["local storage", "storage cap", "space", "disk"]),
        e("Recordings folder", .dvr, ["storage location", "custom folder"], .mobile),
        e("Keep Device Awake", .dvr, ["sleep", "screen", "idle"]),
        e("Delete All Local Recordings", .dvr, ["danger zone", "clear"]),

        // Appearance
        e("Color Theme", .appearance, ["theme", "colors"]),
        e("Light and Dark Mode", .appearance, ["mode", "dark", "light", "true black"]),
        e("Custom Accent Color", .appearance, ["accent", "hex"]),
        e("Glass Effect", .appearance, ["liquid glass", "transparency"]),
        e("Text Size", .appearance, ["font", "larger", "smaller"]),
        e("Subtext Size", .appearance, ["font", "secondary text"]),
        e("Text Contrast", .appearance, ["readability", "brightness"]),
        e("Time Format", .appearance, ["12-hour", "24-hour", "clock"]),

        // General
        e("Default Landing Tab", .general, ["startup", "default tab", "launch"]),
        e("Skip Loading Screen", .general, ["startup", "launch", "splash"]),
        e("Resume Last Channel", .general, ["startup", "mini player", "autoplay"]),
        e("Auto-Rotate", .general, ["orientation", "rotation", "landscape"], .mobile),
        e("Background Refresh", .general, ["epg", "update", "schedule"], .mobile),
        e("Schedule", .general, ["background refresh", "time of day"], .mobile),
        e("Interval", .general, ["background refresh", "how often"], .mobile),
        e("Request Timeout", .general, ["network", "slow connection"]),
        e("Max Retries", .general, ["network", "retry"], .mobile),

        // Remote Control (Apple TV)
        e("Play Channels In", .remoteControl, ["full screen", "mini player"], .tv),
        e("Show Remote Hints", .remoteControl, ["on-screen hints", "tips"], .tv),
        e("While Watching", .remoteControl, ["buttons", "button map"], .tv),
        e("In the TV Guide", .remoteControl, ["buttons", "button map"], .tv),
        e("Additional Buttons", .remoteControl, ["buttons", "button map"], .tv),
        e("Reset to Defaults", .remoteControl, ["button map"], .tv),

        // Sync
        e("iCloud Sync", .sync, ["icloud", "backup"]),
        e("Sync Now", .sync, ["icloud"]),
        e("Push to iCloud", .sync, ["upload", "backup"]),
        e("Pull from iCloud", .sync, ["download", "restore"]),
        e("Clear iCloud Data", .sync, ["wipe", "delete"]),
        e("Dispatcharr Sync", .sync, ["server sync"]),
        e("Push to Dispatcharr", .sync, ["upload"]),
        e("Pull from Dispatcharr", .sync, ["download", "restore"]),

        // Sync Categories
        e("Playlists & Servers", .syncCategories, ["sync"]),
        e("Credentials", .syncCategories, ["passwords", "api keys", "keychain"]),
        e("Favorites", .syncCategories, ["sync"]),
        e("Watch Progress", .syncCategories, ["resume", "sync"]),
        e("Reminders", .syncCategories, ["sync"]),
        e("Remote Button Map", .syncCategories, ["sync", "remote"]),

        // Developer
        e("Debug Logging", .developer, ["logs", "diagnostics"]),
        e("View Log File", .developer, ["logs"]),
        e("Share Log File", .developer, ["logs", "airdrop", "export"]),
        e("Delete All Logs", .developer, ["logs", "clear"]),
        e("Playback Engine", .developer, ["avplayer", "mpv", "player"]),
        e("Advanced Engine Flags", .developer, ["avplayer", "mpv", "hls", "hdr"]),
        e("Metal HDR Engine", .developer, ["hdr", "dolby vision"]),
        e("Force HLS", .developer, ["stream format"]),
        e("iPhone Compact Chrome", .developer, ["experimental ui"], .mobile),

        // About
        e("App Version", .about, ["build", "version"]),
        e("What's New", .about, ["release notes", "changelog"]),
        e("Open Source Licenses", .about, ["licenses", "acknowledgements"]),
        e("Report an Issue", .about, ["bug", "feedback", "support"]),
    ]

    // MARK: - Matching

    /// Case- and diacritic-insensitive form used for every comparison.
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Words of a folded string ("Up / Down Channel Change" -> up, down, channel, change).
    private static func words(_ folded: String) -> [Substring] {
        folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    }

    /// Rank of an entry for a folded query, lower is better; nil = no match.
    ///  0 title starts with the query
    ///  1 a word of the title starts with the query
    ///  2 the title contains the query
    ///  3 a keyword starts with or contains the query
    ///  4 the page name contains the query
    ///  5 every word of the query is found somewhere (title, keywords, page)
    static func rank(_ entry: SettingsSearchEntry, foldedQuery q: String) -> Int? {
        guard !q.isEmpty else { return nil }
        let title = fold(entry.title)
        if title.hasPrefix(q) { return 0 }
        if words(title).contains(where: { $0.hasPrefix(q) }) { return 1 }
        if title.contains(q) { return 2 }
        let keywords = entry.keywords.map(fold)
        if keywords.contains(where: { $0.hasPrefix(q) || $0.contains(q) }) { return 3 }
        let page = fold(entry.pageName)
        if page.contains(q) { return 4 }
        let haystack = ([title, page] + keywords).joined(separator: " ")
        let terms = words(q)
        if terms.count > 1, terms.allSatisfy({ haystack.contains($0) }) { return 5 }
        return nil
    }

    /// Results for a query: entries this platform shows on pages the active
    /// profile may open, best rank first, then index order (stable). An
    /// empty query returns nothing (the page shows the normal Settings root).
    static func search(_ query: String,
                       entries: [SettingsSearchEntry] = SettingsSearchIndex.entries,
                       platform: SettingsSearchPlatforms = .current,
                       isPageVisible: (SettingsDestination) -> Bool = { _ in true },
                       limit: Int = 50) -> [SettingsSearchEntry] {
        let q = fold(query)
        guard !q.isEmpty else { return [] }
        var scored: [(rank: Int, index: Int, entry: SettingsSearchEntry)] = []
        for (i, entry) in entries.enumerated() {
            guard entry.platforms.contains(platform), isPageVisible(entry.page),
                  let r = rank(entry, foldedQuery: q) else { continue }
            scored.append((r, i, entry))
        }
        scored.sort { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }
        return scored.prefix(max(0, limit)).map { $0.entry }
    }
}

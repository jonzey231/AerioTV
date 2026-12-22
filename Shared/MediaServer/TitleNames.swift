import Foundation

// How a title's name is tidied and compared, for a playlist (provider) title and a media server
// title alike. Foundation only, so Scripts/media-server-tests compiles it and drives the shared
// title-match fixtures through the same code the app runs.

/// Folds a title's name the way both sides are compared. The app's own `LibraryMatcher.cleanTitle`
/// does the same for playlist titles; this is its Foundation-only twin for the media server code.
enum LibraryTitle {
    static func clean(_ raw: String) -> String {
        var s = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        s = s.replacingOccurrences(of: "&", with: " and ")
        let scalars = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }
}

/// A provider name made fit to show: `VODDisplayItem` calls these.
enum PlaylistTitleName {
    /// Drops leading quality tags ("4K:", "[HD] ", "UHD - ") from a provider name (Logan
    /// 2026-09-04). Case of the rest is untouched.
    static func strippingQualityPrefix(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            var t = Substring(s)
            if t.first == "[" || t.first == "(" { t = t.dropFirst() }
            guard let tag = ["UHD", "FHD", "4K", "HD", "SD"].first(where: { t.uppercased().hasPrefix($0) }) else { break }
            t = t.dropFirst(tag.count)
            if t.first == "]" || t.first == ")" { t = t.dropFirst() }
            guard let sep = t.first, sep == ":" || sep == "-" || sep == "|" || sep == " " else { break }
            var rest = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
            // "UHD - Title": the space came first, so the dash is still in front.
            if sep == " ", let next = rest.first, next == ":" || next == "-" || next == "|" {
                rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if rest.isEmpty { break }
            s = rest
        }
        return s
    }

    /// Provider names carry a leading language code ("EN - Title"), trailing "(YYYY)",
    /// region/language groups "(GB)", "(ES)", "(DUAL/ES)", "(MULTI)" and quality brackets
    /// "[1080p]" (Logan 2026-09-04). All of it is dropped for display; the language tags surface
    /// on Details.
    static func cleanDisplayName(_ raw: String) -> String {
        var s = strippingQualityPrefix(raw)
        // "EN - ", "EN: ", "EN | " (2-3 uppercase letters, then a separator).
        if let r = s.range(of: #"^[A-Z]{2,3}\s*[-:|]\s+"#, options: .regularExpression) {
            let rest = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { s = rest }
        }
        // Trailing tag groups, repeated: (2026) (GB) (DUAL/ES) (MULTI) [1080p] [4K],
        // and a bare " - 2023" year the way some providers append it (the
        // year has its own line; Android already dropped it, 2026-09-09).
        while let r = s.range(of: #"\s*(\((19|20)\d{2}\)|[-\u{2013}]\s*(19|20)\d{2}|\([A-Z]{2,3}(/[A-Z]{2,3})*\)|\((DUAL|MULTI)(/[A-Z]{2,3})*\)|\[[^\]]{1,12}\])\s*$"#,
                                options: .regularExpression) {
            let head = s[..<r.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !head.isEmpty else { break }
            s = head
        }
        return s
    }

    /// The year a provider appends to a title ("2 Fast 2 Furious (2003)"), used when the row
    /// carries no release date of its own. Empty when there is none.
    static func trailingYear(in raw: String) -> String {
        guard let r = raw.range(of: #"\((19|20)\d{2}\)"#, options: .regularExpression) else { return "" }
        return String(raw[r].dropFirst().dropLast())
    }

    static func strippingTrailingYears(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let r = s.range(of: #"\s*\((19|20)\d{2}\)\s*$"#, options: .regularExpression) {
            let head = s[..<r.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !head.isEmpty else { break }
            s = head
        }
        return s
    }
}

/// One playlist title and the media server's copy of it, as `MediaPlaylistWatch` links them.
enum PlaylistServerLink {
    /// A playlist name folded the way a server title is.
    static func cleanTitle(_ playlistName: String) -> String {
        LibraryTitle.clean(PlaylistTitleName.cleanDisplayName(playlistName))
    }

    /// A "(YYYY)" in a name, for a row with no year of its own. It is the first one: `.backwards`
    /// has no effect on a pattern search, though the option reads as if the last were meant.
    static func yearInName(_ title: String) -> Int? {
        guard let r = title.range(of: #"\((19|20)\d{2}\)"#, options: [.regularExpression, .backwards]) else { return nil }
        return Int(title[r].dropFirst().dropLast())
    }

    /// The server item's id for one playlist title, or nil when there is no single sure copy.
    static func link(id: String, title: String, year: Int?, tmdb: String?, in server: [ServerItem]) -> String? {
        let mine = MatchTitle(id: id, tmdbId: (tmdb?.isEmpty ?? true) ? nil : tmdb, cleanTitle: cleanTitle(title), year: year)
        let theirs = server.map { MatchTitle(id: $0.ratingKey, tmdbId: $0.tmdbId, cleanTitle: LibraryTitle.clean($0.title), year: $0.year) }
        return TitleMatcher.match(server: theirs, playlist: [mine]).links[id]
    }
}

/// Playlist titles looked for on the servers and not found. Each holds only while the libraries stay
/// as they were: once a server answers or is signed in to, the title is looked for again.
struct ServerMisses: Sendable {
    /// Playlist id to the library's turn when it was looked for.
    private var missed: [String: Int] = [:]

    func has(_ id: String, at turn: Int) -> Bool { missed[id] == turn }
    mutating func add(_ id: String, at turn: Int) { missed[id] = turn }
    mutating func remove(_ id: String) { missed[id] = nil }
}

/// The playlist's copy of one media server title among rows already found by name
/// (`PlaylistLookup.byName`): the first row the matcher pairs with it, by id.
enum PlaylistNameMatch {
    struct Row: Sendable, Equatable {
        let id: String
        let tmdbId: String?
        let year: Int?
    }

    static func pick(tmdbId: String?, name: String, year: Int?, rows: [Row]) -> String? {
        let theirs = rows.map { MatchTitle(id: $0.id, tmdbId: ($0.tmdbId?.isEmpty ?? true) ? nil : $0.tmdbId, cleanTitle: name, year: $0.year) }
        let wanted = MatchTitle(id: "", tmdbId: (tmdbId?.isEmpty ?? true) ? nil : tmdbId, cleanTitle: name, year: year)
        let links = TitleMatcher.match(server: [wanted], playlist: theirs).links
        return rows.first { links[$0.id] != nil }?.id
    }
}

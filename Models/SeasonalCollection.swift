import Foundation

/// Holiday collections for the Movies tab (Android parity): a filter across
/// the WHOLE library rather than one provider group. A title belongs to a
/// collection when a keyword matches a whole word in its name, or a keyword
/// appears in its provider group name. With a TMDB key the match is driven by
/// TMDB's own keyword tags instead (see `tmdbKeywords`), which also catches
/// titles with no holiday word in the name (Home Alone).
///
/// `months` are the calendar months (1-12) the collection is in season; the
/// row lists in-season collections first.
enum SeasonalCollection: String, CaseIterable, Identifiable, Sendable {
    case christmas, halloween, thanksgiving, valentines, easter

    var id: String { rawValue }

    var label: String {
        switch self {
        case .christmas: return "Christmas"
        case .halloween: return "Halloween"
        case .thanksgiving: return "Thanksgiving"
        case .valentines: return "Valentine's"
        case .easter: return "Easter"
        }
    }

    var emoji: String {
        switch self {
        case .christmas: return "\u{1F384}"
        case .halloween: return "\u{1F383}"
        case .thanksgiving: return "\u{1F983}"
        case .valentines: return "\u{1F49D}"
        case .easter: return "\u{1F423}"
        }
    }

    var months: Set<Int> {
        switch self {
        case .christmas: return [11, 12]
        case .halloween: return [9, 10]
        case .thanksgiving: return [11]
        case .valentines: return [1, 2]
        case .easter: return [3, 4]
        }
    }

    /// Whole-word title matches (plural "s" allowed).
    var titleWords: [String] {
        switch self {
        case .christmas:
            return ["christmas", "xmas", "santa", "noel", "grinch", "scrooge", "nutcracker", "reindeer",
                    "rudolph", "frosty", "elf", "north pole", "polar express", "mistletoe", "snowman",
                    "yule", "jingle", "krampus", "home alone", "love actually", "wonderful life"]
        case .halloween:
            return ["halloween", "haunted", "haunting", "ghost", "witch", "zombie", "vampire", "werewolf",
                    "frankenstein", "dracula", "hocus pocus", "trick r treat", "pumpkin", "spooky", "scream",
                    "nightmare", "exorcist", "conjuring", "evil dead", "poltergeist", "beetlejuice",
                    "addams family", "casper", "goosebumps", "coraline"]
        case .thanksgiving:
            return ["thanksgiving", "pilgrim", "harvest", "planes trains", "turkey day", "friendsgiving"]
        case .valentines:
            return ["valentine", "cupid", "romeo", "love story", "love actually", "sleepless in seattle",
                    "when harry met sally", "the notebook"]
        case .easter:
            return ["easter", "bunny", "egg hunt", "peter rabbit", "passion of the christ", "easter parade"]
        }
    }

    /// Substrings of a provider group name that put the whole group in.
    var categoryWords: [String] {
        switch self {
        case .christmas: return ["christmas", "xmas", "holiday"]
        case .halloween: return ["halloween", "horror", "spooky"]
        case .thanksgiving: return ["thanksgiving"]
        case .valentines: return ["valentine", "romance"]
        case .easter: return ["easter"]
        }
    }

    /// TMDB keywords whose tagged movies define the collection when a key is
    /// set. Each is resolved by EXACT name (TMDB has no plain "easter"
    /// keyword, only "easter island" and the like, so a fuzzy first hit would
    /// be wrong); a name TMDB does not have is skipped. Movies tagged with
    /// ANY of them count.
    var tmdbKeywords: [String] {
        switch self {
        case .christmas:
            return ["christmas", "xmas", "santa claus", "christmas tree", "christmas special",
                    "christmas music", "christmas eve", "christmas carols", "holiday season"]
        case .halloween: return ["halloween", "trick or treating", "halloween party", "jack-o'-lantern"]
        case .thanksgiving: return ["thanksgiving"]
        case .valentines: return ["valentine's day"]
        case .easter: return ["easter", "easter bunny", "easter egg hunt"]
        }
    }

    /// Title words unambiguous enough to count even when TMDB has no tag for
    /// the title (TMDB lists are popularity-ordered and capped).
    var strongWords: [String] {
        switch self {
        case .christmas: return ["christmas", "xmas", "santa", "grinch", "scrooge", "nutcracker", "rudolph"]
        case .halloween: return ["halloween", "hocus pocus", "trick r treat", "pumpkin"]
        case .thanksgiving: return ["thanksgiving", "friendsgiving"]
        case .valentines: return ["valentine", "cupid"]
        case .easter: return ["easter", "peter rabbit"]
        }
    }

    /// All collections, the ones in season for `month` (1-12) first. Stable
    /// within each group.
    static func ordered(month: Int = Calendar.current.component(.month, from: Date())) -> [SeasonalCollection] {
        allCases.enumerated()
            .sorted { a, b in
                let ka = a.element.months.contains(month) ? 0 : 1
                let kb = b.element.months.contains(month) ? 0 : 1
                return ka != kb ? ka < kb : a.offset < b.offset
            }
            .map(\.element)
    }

    /// `\b(?:a|b|c)s?\b`, case-insensitive; nil for an empty list.
    static func wordRegex(_ words: [String]) -> NSRegularExpression? {
        guard !words.isEmpty else { return nil }
        let alternation = words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return try? NSRegularExpression(pattern: "\\b(?:" + alternation + ")s?\\b", options: [.caseInsensitive])
    }
}

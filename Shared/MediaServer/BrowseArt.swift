import Foundation

/// What a Browse tile shows from TMDB: a studio's or network's logo, or a holiday collection's
/// backdrop. Pure parsing, so the tests can run it; the fetching is BrowseArtStore. Ported from
/// the Android app (core/network/BrowseArt.kt).
enum BrowseArtParse {
    static let logoBase = "https://image.tmdb.org/t/p/w300"
    static let backdropBase = "https://image.tmdb.org/t/p/w780"

    /// The tile's key: "brand:studio:2", "brand:network:213". Studio and network ids overlap
    /// (2 is Disney and ABC), so the kind is part of it.
    static func key(_ brand: Brand) -> String { "brand:\(brand.isStudio ? "studio" : "network"):\(brand.id)" }
    /// "collection:christmas".
    static func collectionKey(_ id: String) -> String { "collection:\(id)" }

    /// Logos whose letters are cut out of a solid shape (the Warner Bros. shield, the ABC disc):
    /// drawn in white they become a blank shape, so they keep their own colors.
    static let solidLogoKeys: Set<String> = ["brand:studio:174", "brand:network:2"]
    static func drawsWhite(key: String) -> Bool { !solidLogoKeys.contains(key) }

    private struct Logo: Decodable {
        let logoPath: String?
        enum CodingKeys: String, CodingKey { case logoPath = "logo_path" }
    }

    private struct Keywords: Decodable {
        let results: [Hit]?
        struct Hit: Decodable {
            let id: Int?
            let name: String?
        }
    }

    private struct Discover: Decodable {
        let results: [Row]?
        struct Row: Decodable {
            let backdropPath: String?
            enum CodingKeys: String, CodingKey { case backdropPath = "backdrop_path" }
        }
    }

    /// TMDB's /company/{id} or /network/{id}: the logo, or nil when it has none.
    static func logoURL(_ data: Data) -> String? {
        guard let path = (try? JSONDecoder().decode(Logo.self, from: data))?.logoPath, path.hasPrefix("/") else { return nil }
        return logoBase + path
    }

    /// The id of the keyword named exactly `name` (any case) in a /search/keyword answer. The
    /// search is fuzzy: "easter" would otherwise land on "easter island".
    static func keywordID(_ data: Data, name: String) -> Int? {
        let hits = (try? JSONDecoder().decode(Keywords.self, from: data))?.results ?? []
        return hits.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame && $0.id != nil }?.id
    }

    /// The first backdrop in a /discover/movie answer, which is sorted most popular first.
    static func backdropURL(_ data: Data) -> String? {
        let rows = (try? JSONDecoder().decode(Discover.self, from: data))?.results ?? []
        guard let path = rows.lazy.compactMap({ $0.backdropPath }).first(where: { $0.hasPrefix("/") }) else { return nil }
        return backdropBase + path
    }
}

/// A Browse tile's tint, picked by name so a tile keeps its color, the same one as on Android.
enum BrowseTileHue {
    /// The eight tints, as 0xRRGGBB.
    static let hues: [UInt32] = [0x7A2E2E, 0x2E5A7A, 0x5A3E7A, 0x2E6A55, 0x7A5A2E, 0x3E4D7A, 0x6E3E5E, 0x3E6E6E]
    /// The amber of the "This season" tag.
    static let seasonTag: UInt32 = 0xFFC24D

    /// Which tint `name` takes: Java's String.hashCode, floor-modulo the count.
    static func index(_ name: String) -> Int {
        var h: Int32 = 0
        for unit in name.utf16 { h = h &* 31 &+ Int32(unit) }
        let n = Int32(hues.count)
        return Int(((h % n) + n) % n)
    }
}

// The cross-app fixtures (fixtures/title-match-cases.json and fixtures/sync-cases.json, the same
// files as in AerioTV-Android and AerioTV-Roku) run through Apple's own code.

import Foundation

// MARK: Known differences
//
// Cases one of Apple's matching paths does not agree with yet, by path and case name, with the
// reason. A listed case that starts agreeing fails the run, so the list never goes stale.

private let titlePathBatch = "matcher (playlist rows together)"
private let titlePathRow = "row by row (MediaPlaylistWatch)"
private let titlePathBadge = "poster badges (PlexCopyIndex)"

private let knownTitleDifferences: [String: [String: String]] = [
    titlePathRow: [
        "playlist copies with different ids under one name stay unpaired":
            "links one playlist row at a time, so it cannot see that another copy under the same name carries a different id",
    ],
    titlePathBadge: [
        "playlist copies with different ids under one name stay unpaired":
            "looks up one card at a time, so it cannot see that another copy under the same name carries a different id",
        "quality prefix is dropped":
            "the badge folds the name with strippingTrailingYears, not cleanDisplayName, so a \"4K | \" prefix stays in the name",
        "bracketed quality prefix is dropped":
            "the badge folds the name with strippingTrailingYears, not cleanDisplayName, so a \"[UHD] \" prefix stays in the name",
        "every playlist copy of one film pairs":
            "the \"4K | \" copy keeps its prefix in the badge's fold (see above), so only the plain copy gets the badge",
        "the same film in two server libraries is one title":
            "the index counts two Plex copies of one film (same TMDB id) as two titles under that name, so a card with no id gets no badge",
    ],
]

private let knownSyncDifferences: [String: String] = [:]

// MARK: Title matching

private struct FixtureTitle {
    let id: String
    let title: String
    let year: Int?
    let tmdbId: String?
}

private func fixtureTitles(_ any: Any?) -> [FixtureTitle] {
    ((any as? [Any]) ?? []).compactMap { el in
        guard let o = el as? [String: Any], let id = o["id"] as? String, let title = o["title"] as? String else { return nil }
        let tmdb = (o["tmdbId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return FixtureTitle(id: id, title: title, year: (o["year"] as? NSNumber)?.intValue, tmdbId: tmdb)
    }
}

/// The year the app gives a playlist row: its own, else the one in its name (`VODDisplayItem.init`).
private func rowYear(_ row: FixtureTitle) -> Int? { row.year ?? Int(PlaylistTitleName.trailingYear(in: row.title)) }

private func serverItems(_ titles: [FixtureTitle]) -> [ServerItem] {
    titles.map { ServerItem(ratingKey: $0.id, type: .movie, title: $0.title, year: $0.year, thumb: nil, summary: nil,
                            partKey: nil, season: nil, episode: nil, tmdbId: $0.tmdbId) }
}

private func pathLinks(path: String, playlist: [FixtureTitle], server: [FixtureTitle]) -> [String: String] {
    let items = serverItems(server)
    switch path {
    case titlePathBatch:
        let mine = playlist.map { MatchTitle(id: $0.id, tmdbId: $0.tmdbId, cleanTitle: PlaylistServerLink.cleanTitle($0.title), year: rowYear($0)) }
        let theirs = server.map { MatchTitle(id: $0.id, tmdbId: $0.tmdbId, cleanTitle: LibraryTitle.clean($0.title), year: $0.year) }
        return TitleMatcher.match(server: theirs, playlist: mine).links
    case titlePathRow:
        var out: [String: String] = [:]
        for row in playlist {
            let year = row.year ?? PlaylistServerLink.yearInName(row.title)
            if let hit = PlaylistServerLink.link(id: row.id, title: row.title, year: year, tmdb: row.tmdbId, in: items) { out[row.id] = hit }
        }
        return out
    default:
        // MediaTitleStatus.libraryBadge: strippingTrailingYears, then LibraryTitle.clean.
        let index = PlexCopyIndex(items: items, clean: LibraryTitle.clean)
        var out: [String: String] = [:]
        for row in playlist {
            let clean = LibraryTitle.clean(PlaylistTitleName.strippingTrailingYears(row.title))
            if let hit = index.copy(tmdbId: row.tmdbId, cleanTitle: clean, year: rowYear(row)) { out[row.id] = hit.ratingKey }
        }
        return out
    }
}

private func titleMatchFixtureTests() {
    let root = fixtureObject("title-match-cases.json")
    eq(root["version"] as? Int, 1, "title cases: version")
    check((root["about"] as? String)?.contains("AerioTV-Apple (Scripts/media-server-tests/fixtures)") == true, "title cases: the shared file")
    let cases = (root["cases"] as? [[String: Any]]) ?? []
    check(cases.count >= 20, "title cases: all read (\(cases.count))")
    var names = Set<String>()
    var agreed = 0, known = 0
    for path in [titlePathBatch, titlePathRow, titlePathBadge] {
        for c in cases {
            let name = c["name"] as? String ?? "?"
            names.insert(name)
            let playlist = fixtureTitles(c["playlist"]), server = fixtureTitles(c["server"])
            check(!playlist.isEmpty && !server.isEmpty, "title case has rows: \(name)")
            let want = (c["links"] as? [String: String]) ?? [:]
            let got = pathLinks(path: path, playlist: playlist, server: server)
            if let reason = knownTitleDifferences[path]?[name] {
                known += 1
                check(got != want, "\(path): \"\(name)\" now agrees; take it off the known differences (\(reason))")
            } else {
                if got == want { agreed += 1 }
                eq(got, want, "\(path): \(name)")
            }
        }
    }
    for (path, listed) in knownTitleDifferences {
        for name in listed.keys { check(names.contains(name), "\(path): known difference \"\(name)\" names no case") }
    }
    print("title cases: \(cases.count) cases x 3 paths, \(agreed) agree, \(known) known differences")
}

// MARK: Synced setup

/// What an app reads from one document, in the fixture's terms.
private func reading(_ doc: SharedSetup.Doc, _ field: String) -> Any? {
    switch field {
    case "plexServerId": return SharedSetup.plexOf(doc)?.serverId
    case "plexServerName": return SharedSetup.plexOf(doc)?.serverName
    case "plexLibraries": return SharedSetup.plexOf(doc)?.libraries?.sorted()
    case "seerrUrl": return SharedSetup.seerrURL(doc)
    case "notifyReady": return SharedSetup.flag(doc, part: "notifyReady")
    case "playlistWatch": return SharedSetup.flag(doc, part: "playlistWatch")
    case "perProfile": return SharedSetup.flag(doc, part: SharedSetup.perProfile)
    case "embyServerId": return SharedSetup.serverOf(doc, .emby)?.serverId
    case "embyServerName": return SharedSetup.serverOf(doc, .emby)?.serverName
    case "embyLibraries": return SharedSetup.serverOf(doc, .emby)?.libraries?.sorted()
    case "jellyfinServerId": return SharedSetup.serverOf(doc, .jellyfin)?.serverId
    case "jellyfinServerName": return SharedSetup.serverOf(doc, .jellyfin)?.serverName
    case "jellyfinLibraries": return SharedSetup.serverOf(doc, .jellyfin)?.libraries?.sorted()
    case "seerrKind": return SharedSetup.seerrKind(doc)
    default: return "unknown field \(field)"
    }
}

/// Fixture and reading compared as JSON text, so null, strings, flags and lists all compare.
private func same(_ got: Any?, _ want: Any?) -> Bool { asText(got) == asText(want) }

private func asText(_ v: Any?) -> String {
    guard let v, !(v is NSNull) else { return "null" }
    if let list = v as? [String] { return "[" + list.sorted().joined(separator: ",") + "]" }
    if let b = v as? Bool { return b ? "true" : "false" }
    return "\(v)"
}

private func expectReads(_ doc: SharedSetup.Doc, _ expect: [String: Any], _ what: String) {
    for field in expect.keys.sorted() {
        let got = reading(doc, field)
        check(same(got, expect[field]), "\(what): \(field): expected \(asText(expect[field])), got \(asText(got))")
    }
}

private func syncFixtureTests() {
    let root = fixtureObject("sync-cases.json")
    eq(root["version"] as? Int, 1, "sync cases: version")
    var ran = 0
    func run(_ group: String, _ body: ([String: Any], String) -> Void) {
        for c in (root[group] as? [[String: Any]]) ?? [] {
            let name = c["name"] as? String ?? "?"
            if let reason = knownSyncDifferences[name] { print("sync: known difference \"\(name)\": \(reason)"); continue }
            ran += 1
            body(c, name)
        }
    }
    run("reads") { c, name in
        let doc = c["doc"] as? SharedSetup.Doc ?? [:]
        expectReads(doc, c["expect"] as? [String: Any] ?? [:], "read \(name)")
        // The same document through the Dispatcharr Sync wire object reads the same.
        let wire = MediaSyncWire.object(doc).map(MediaSyncWire.doc)
        check(wire.map { SharedSetup.equal($0, doc) } ?? false, "read \(name): survives the wire object")
    }
    run("merges") { c, name in
        let a = c["a"] as? SharedSetup.Doc ?? [:], b = c["b"] as? SharedSetup.Doc ?? [:]
        let ab = SharedSetup.merge(a, b), ba = SharedSetup.merge(b, a)
        check(SharedSetup.equal(ab, ba), "merge \(name): order does not matter")
        expectReads(ab, c["expect"] as? [String: Any] ?? [:], "merge \(name) (a then b)")
        expectReads(ba, c["expect"] as? [String: Any] ?? [:], "merge \(name) (b then a)")
        check(SharedSetup.equal(SharedSetup.merge(ab, ab), ab), "merge \(name): merging again changes nothing")
    }
    run("tolerance") { c, name in
        let doc = c["doc"] as? SharedSetup.Doc ?? [:]
        expectReads(doc, c["expect"] as? [String: Any] ?? [:], "tolerate \(name)")
        // Merged with a normal setup, the odd document neither breaks it nor is dropped.
        let normal: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://other.example.test", changedAt: 1)]
        let merged = SharedSetup.merge(doc, normal)
        check(Set(merged.keys).isSuperset(of: doc.keys), "tolerate \(name): every part is kept")
        check(SharedSetup.equal(merged, SharedSetup.merge(normal, doc)), "tolerate \(name): merge order does not matter")
    }
    // Each other server's setup part and the request server's sign-in kind; a case with `a` and `b`
    // is merged first.
    for kind in ServerKind.userKinds {
        run(kind.id) { c, name in
            let expect = c["expect"] as? [String: Any] ?? [:]
            if let doc = c["doc"] as? SharedSetup.Doc {
                expectReads(doc, expect, "\(kind.id) \(name)")
                let wire = MediaSyncWire.object(doc).map(MediaSyncWire.doc)
                check(wire.map { SharedSetup.equal($0, doc) } ?? false, "\(kind.id) \(name): survives the wire object")
                return
            }
            let a = c["a"] as? SharedSetup.Doc ?? [:], b = c["b"] as? SharedSetup.Doc ?? [:]
            let ab = SharedSetup.merge(a, b)
            check(SharedSetup.equal(ab, SharedSetup.merge(b, a)), "\(kind.id) \(name): order does not matter")
            expectReads(ab, expect, "\(kind.id) \(name)")
        }
    }
    let groups = root.keys.filter { !["about", "version"].contains($0) }.sorted()
    eq(groups, ["emby", "jellyfin", "merges", "reads", "tolerance"], "sync cases: every group is run")
    let all = groups.reduce(0) { $0 + ((root[$1] as? [Any])?.count ?? 0) }
    eq(ran + knownSyncDifferences.count, all, "sync cases: every case is run")
    check(ran >= 25, "sync cases: all read (\(ran))")
    print("sync cases: \(ran) run, \(knownSyncDifferences.count) known differences")
}

func sharedFixtureTests() {
    titleMatchFixtureTests()
    syncFixtureTests()
}

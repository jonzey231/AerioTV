// Every mix a home can have: a playlist or not, with any of the media servers or none (Android
// ServerMixTest). A new `ServerKind` joins on its own. Each server holds "Dune", also in the
// playlist, under the same number, so ids that would collide always meet, and a movie and a show
// only it has.

import Foundation

@MainActor private struct Mix {
    let playlist: Bool
    let kinds: [ServerKind]
    let servers: [ServerKind: FakeServer]

    init(playlist: Bool, _ kinds: [ServerKind]) {
        self.playlist = playlist
        self.kinds = kinds
        servers = Dictionary(uniqueKeysWithValues: kinds.enumerated().map { i, kind in
            (kind, FakeServer(kind, id: Self.tag(kind),
                              movies: [aMovie("10", tmdb: "438631", title: "Dune", year: 2021), aMovie("11", tmdb: "\(1000 + i)", title: "Only on \(kind.label)", year: 2020)],
                              shows: [aShow("12", tmdb: "\(2000 + i)")]))
        })
    }

    nonisolated static func tag(_ kind: ServerKind) -> String { kind.tag("s-\(kind.id)") }
    nonisolated static func key(_ kind: ServerKind, _ local: String) -> String { ServerRef.global(tag: tag(kind), local) }

    var name: String {
        let parts = (playlist ? ["playlist"] : []) + kinds.map(\.label)
        return parts.isEmpty ? "nothing" : parts.joined(separator: " + ")
    }
    /// In the order a title offers its servers: by name.
    var inOrder: [ServerKind] { kinds.sorted { $0.label < $1.label } }

    /// Reads them all side by side, as the app does.
    func read(into library: inout MultiServerLibrary, _ from: [ServerKind]) async {
        let sessions = Dictionary(uniqueKeysWithValues: from.map { (Self.tag($0), TaggedSession(servers[$0]!)) })
        await ServerLibraryReader.each(Array(sessions.keys), session: { sessions[$0] }) { await ServerLibraryReader.read($0) } take: { _, rows in library.take(rows) }
    }
    func keys(_ kinds: [ServerKind]) -> Set<String> { Set(kinds.flatMap { kind in ["10", "11", "12"].map { Self.key(kind, $0) } }) }
}

private func keys(_ library: MultiServerLibrary) -> Set<String> { Set(library.servers.flatMap { ($0.movies + $0.shows).map(\.ratingKey) }) }

@MainActor func serverMixTests() async {
    defer { ServerNaming.setUp([.plex], requests: nil) }
    let all = ServerKind.allCases
    var ran = 0
    for playlist in [false, true] {
        for bits in 0..<(1 << all.count) {
            await run(Mix(playlist: playlist, all.enumerated().filter { bits >> $0.offset & 1 == 1 }.map(\.element)))
            ran += 1
        }
    }
    eq(ran, 16, "every mix of a playlist and three servers")
}

@MainActor private func run(_ mix: Mix) async {
    let what = mix.name, kinds = mix.kinds
    /// What one refresh asks of a server on its own: its libraries, and one page of each of the two.
    let alone = ["libraries", "page m 0", "page s 0"]
    ServerNaming.setUp(kinds, requests: nil)

    // Each server's titles are kept apart, and each is asked only what it is asked alone.
    var library = MultiServerLibrary()
    await mix.read(into: &library, kinds)
    eq(keys(library), mix.keys(kinds), "\(what): titles")
    for (kind, server) in mix.servers { eq(server.calls, alone, "\(what): asked of \(kind.label)") }

    // A title everyone has is one poster offering every server; each server's own are one each.
    let copies = mix.inOrder.map { Mix.key($0, "10") }
    eq(library.movies.count, kinds.isEmpty ? 0 : kinds.count + 1, "\(what): posters")
    eq(library.shows.count, kinds.count, "\(what): shows")
    if let poster = library.movies.first(where: { $0.title == "Dune" }) {
        eq(library.copies(of: poster.ratingKey, isMovie: true).map(\.ratingKey), copies, "\(what): every server's copy")
        eq(library.copies(of: poster.ratingKey, isMovie: true).map { ServerRef.label(of: $0.ratingKey) }, mix.inOrder.map(\.label), "\(what): a play button for each, by name")
    }
    let link = PlaylistServerLink.link(id: "dune", title: "Dune", year: 2021, tmdb: "438631", in: library.movies)
    if mix.playlist { eq(link, copies.first, "\(what): the playlist's own copy finds them") }

    // Words.
    let named = kinds.count > 1 ? "Media Server" : kinds.first?.label ?? "Plex"
    eq(SourceBadge.of(onPlex: !kinds.isEmpty, inPlaylist: mix.playlist),
       kinds.isEmpty ? (mix.playlist ? "In Playlist" : nil) : mix.playlist ? "\(named) + Playlist" : "On \(named)", "\(what): badge")
    let subtitle = MediaServerCopy.subtitle(Set(kinds), seerr: false)
    check(kinds.isEmpty ? subtitle == "Not connected" : kinds.allSatisfy { subtitle.contains($0.label) }, "\(what): settings row \(subtitle)")

    for one in kinds {
        let rest = kinds.filter { $0 != one }
        // One server offline keeps its titles and holds up no other.
        mix.servers.values.forEach { $0.clearCalls() }
        mix.servers[one]!.setSilent(true)
        await mix.read(into: &library, kinds)
        mix.servers[one]!.setSilent(false)
        eq(keys(library), mix.keys(kinds), "\(what): \(one.label) offline")
        for kind in rest { eq(mix.servers[kind]!.calls, alone, "\(what): \(kind.label) with \(one.label) offline") }

        // Signing out of one leaves every other as it was, and signing in brings its titles back.
        library.keepOnly(Set(rest.map(Mix.tag)))
        eq(keys(library), mix.keys(rest), "\(what): signed out of \(one.label)")
        await mix.read(into: &library, [one])
        eq(keys(library), mix.keys(kinds), "\(what): signed in to \(one.label) again")
    }

    // Progress reaches every server, and one that does not answer is held alone.
    guard let title = library.movies.first(where: { $0.title == "Dune" }), let down = mix.inOrder.last else { return }
    mix.servers.values.forEach { $0.clearCalls() }
    mix.servers[down]!.setSilent(true)
    let whole = library
    let watch = ServerWatch(ServerWatch.Host(
        library: { whole },
        session: { tag in kinds.first { Mix.tag($0) == tag }.map { TaggedSession(mix.servers[$0]!) } },
        serverIds: { Dictionary(uniqueKeysWithValues: kinds.map { (Mix.tag($0), "s-\($0.id)") }) },
        nowMs: { 1 }, save: { _ in }))
    let watched = WatchedTitle(key: title.ratingKey, durationMs: title.durationMs, checksLength: mix.playlist)
    await watch.report(watched, state: "stopped", positionMs: 60_000, durationMs: title.durationMs).value
    mix.servers[down]!.setSilent(false)
    for kind in kinds { eq(mix.servers[kind]!.calls, ["stopped 10 60000"], "\(what): \(kind.label) is told") }
    eq(watch.pending.map(\.ratingKey), [Mix.key(down, "10")], "\(what): only \(down.label)'s is held")

    // Each sign-in is kept on its own.
    var config = MediaServerConfig()
    let users = kinds.filter { $0 != .plex }
    if kinds.contains(.plex) { config.plexServerId = "home" }
    for kind in users { config[kind] = ServerAccount(serverId: "s-\(kind.id)", serverName: kind.label, userId: "u", userName: "sam", changedAt: 1) }
    for gone in users {
        var left = config
        left[gone] = ServerAccount(changedAt: 2)
        check(!left[gone].connected && users.allSatisfy { $0 == gone || left[$0] == config[$0] } && left.plexConnected == config.plexConnected, "\(what): signed out of \(gone.label) alone")
    }
}

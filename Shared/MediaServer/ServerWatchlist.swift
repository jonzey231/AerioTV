import Foundation

/// The watchlists media servers keep themselves: Emby's favorites. Plex's lives on plex.tv instead.
/// Titles come out in `PlexWatch`'s shape so the Watchlist takes both the same way; its
/// `discoverKey` is then the title's global server key.
///
/// Only servers other than Plex are asked, so a Plex-only household makes no call here. A read is
/// kept for five minutes, so moving between tabs does not ask again; favoriting a title here makes
/// the next read go to the server. Ported from the Android app (core/media/ServerWatchlist.kt).
@MainActor
final class ServerWatchlist {
    struct Host {
        /// The servers set up, by tag. Plex among them is left out here.
        var tags: @MainActor () -> [String]
        var session: @MainActor @Sendable (_ tag: String) async -> TaggedSession?
        var now: @MainActor () -> Date
        var changed: @MainActor ([PlexWatch]) -> Void
    }

    static let staleAfter: TimeInterval = 5 * 60

    private let host: Host
    private var byTag: [String: [PlexWatch]] = [:]
    private var readAt: Date?
    /// Moves when the sign-in changes, so an answer for the last one is dropped.
    private var turn = 0

    init(_ host: Host) { self.host = host }

    private var tags: [String] { host.tags().filter { $0 != ServerRef.plexTag } }

    var items: [PlexWatch] { byTag.keys.sorted(by: ServerRef.tagPrecedes).flatMap { byTag[$0] ?? [] } }

    /// Every server asked has answered at least once, so a title that is not here is not a favorite.
    var known: Bool { tags.allSatisfy { byTag[$0] != nil } }

    /// Reads every server's favorites at once, unless that was done lately. A server that does not
    /// answer keeps its titles from the last read, and the next refresh asks again.
    func refresh() async {
        if let readAt, host.now().timeIntervalSince(readAt) < Self.staleAfter { return }
        let asked = tags
        guard !asked.isEmpty else { return }
        let mine = turn
        var answers: [String: [PlexWatch]] = [:]
        await ServerLibraryReader.each(asked, session: host.session) { await $0.favorites() } take: { tag, found in
            answers[tag] = found.compactMap { item in
                guard item.type == .movie || item.type == .show else { return nil }
                return PlexWatch(discoverKey: item.ratingKey, isMovie: item.type == .movie, title: item.title, year: item.year, tmdbId: item.tmdbId)
            }
        }
        guard mine == turn else { return }
        readAt = answers.count == asked.count ? host.now() : nil
        change { $0.merge(answers) { _, new in new } }
    }

    /// Makes each of `keys` (global keys) a favorite on its server, or not. Plex's are left alone.
    func set(_ keys: [String], on: Bool) async {
        let own = keys.filter { ServerRef.tag(of: $0) != ServerRef.plexTag }
        guard !own.isEmpty else { return }
        let mine = turn
        var taken = Set<String>()
        let byServer = Dictionary(grouping: own, by: { ServerRef.tag(of: $0) })
        await ServerLibraryReader.each(Array(byServer.keys), session: host.session) { server in
            var done: [String] = []
            for key in byServer[server.tag] ?? [] {
                if await server.setFavorite(key, on: on) { done.append(key) }
            }
            return done
        } take: { _, done in taken.formUnion(done) }
        guard mine == turn, !taken.isEmpty else { return }
        readAt = nil
        if !on { change { lists in for tag in lists.keys { lists[tag]?.removeAll { taken.contains($0.discoverKey) } } } }
    }

    /// Another profile or another account: these favorites are not this one's.
    func reset() {
        turn += 1
        readAt = nil
        change { $0 = [:] }
    }

    private func change(_ edit: (inout [String: [PlexWatch]]) -> Void) {
        let before = items
        edit(&byTag)
        if items != before { host.changed(items) }
    }
}

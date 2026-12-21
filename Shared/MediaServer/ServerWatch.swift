import Foundation

/// A title being watched, by its global key, and where to find it on other servers.
struct WatchedTitle: Sendable, Equatable {
    struct Episode: Sendable, Equatable {
        let showKey: String
        let season: Int
        let number: Int
    }

    let key: String
    /// The server copy's length. 0 when not known.
    var durationMs: Int64
    /// Set for an episode: its show, season and number, which find it on another server.
    var episode: Episode?
    /// What plays is another file (a playlist copy), so its position only counts in a copy as long.
    var checksLength: Bool

    init(key: String, durationMs: Int64 = 0, episode: Episode? = nil, checksLength: Bool = false) {
        self.key = key
        self.durationMs = durationMs
        self.episode = episode
        self.checksLength = checksLength
    }

    init(_ item: ServerItem) {
        self.init(key: item.ratingKey, durationMs: item.durationMs)
        if item.type == .episode, let show = item.showKey, let season = item.season, let number = item.episode {
            episode = Episode(showKey: show, season: season, number: number)
        }
    }
}

/// Tells the media servers what is being watched. Every server that has the title is told, so they
/// all resume at the same spot; other servers' copies are only looked for when more than one server
/// is set up, so one server costs exactly what it did. A copy of another length is told only
/// whether the title was watched, never a position that would land somewhere else in it.
///
/// Reports of one title go out one after another, in the order they were made, and a "playing"
/// still waiting when something newer is reported is dropped: a late one can never follow the
/// "stopped" and leave the server showing the title as playing. A stop or a mark a server did not
/// take is kept and sent later. The rules are the Android app's (core/media/MediaServerWatch.kt).
@MainActor
final class ServerWatch {
    /// What this needs from the app.
    struct Host {
        var library: @MainActor () -> MultiServerLibrary
        /// The session for a server's tag, reaching it first when needed; nil when it does not answer.
        var session: @MainActor @Sendable (_ tag: String) async -> TaggedSession?
        /// The servers set up: tag to the id held reports are filed under.
        var serverIds: @MainActor () -> [String: String]
        var nowMs: @MainActor () -> Int64
        /// The held reports changed.
        var save: @MainActor ([PendingReports.Report]) -> Void
    }

    private struct Copy: Sendable {
        let key: String
        let durationMs: Int64
        let checksLength: Bool
    }

    private let host: Host
    /// Watch state a server has not taken yet.
    private(set) var pending: [PendingReports.Report] = []
    /// The last thing under way for each title, and how many reports it has had.
    private var tails: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var reports: [String: Int] = [:]
    private var nextId = 0
    /// Other servers' copies of what is playing now, looked up once per playback.
    private var others: [String: [Copy]] = [:]

    init(_ host: Host) { self.host = host }

    /// Another profile or another account: what was found for the last one is not this one's.
    func reset(pending: [PendingReports.Report]) {
        self.pending = pending
        others = [:]
    }

    /// `state` is "playing", "paused" or "stopped". The report takes its place in line before this returns.
    @discardableResult
    func report(_ title: WatchedTitle, state: String, positionMs: Int64, durationMs: Int64) -> Task<Void, Never> {
        let number = (reports[title.key] ?? 0) + 1
        reports[title.key] = number
        return line(title.key) { [weak self] in
            guard let self else { return }
            if state != "stopped" && self.reports[title.key] != number { return }
            await self.send(title, state: state, positionMs: positionMs, durationMs: durationMs)
        }
    }

    @discardableResult
    func mark(_ title: WatchedTitle, watched: Bool) -> Task<Void, Never> {
        line(title.key) { [weak self] in
            guard let self else { return }
            let answers = await self.tell(await self.copies(title, remember: false)) { copy, session in
                await session.markWatched(copy.key, watched: watched)
            }
            for (copy, ok) in answers {
                if ok { self.release(copy.key) } else { self.keep(copy.key, 0, copy.durationMs, watched: watched) }
            }
        }
    }

    /// Marks a season's episodes on every server that has them. Each server's episodes are read once
    /// and only those that differ are sent. A server is told one at a time, and one that fails twice
    /// in a row is not asked again: the rest is held for it.
    @discardableResult
    func markAll(_ titles: [WatchedTitle], watched: Bool) -> Task<Void, Never> {
        line(titles.map(\.key)) { [weak self] in
            guard let self else { return }
            let session = self.host.session
            let byServer = Dictionary(grouping: await self.unlike(titles, watched: watched)) { ServerRef.tag(of: $0.key) }
            let answers: [(copy: Copy, ok: Bool)] = await withTaskGroup(of: [(copy: Copy, ok: Bool)].self) { group in
                for (tag, copies) in byServer {
                    group.addTask {
                        guard let server = await session(tag) else { return copies.map { (copy: $0, ok: false) } }
                        var out: [(copy: Copy, ok: Bool)] = []
                        var failed = 0
                        for copy in copies {
                            var ok = false
                            if failed < 2 { ok = await server.markWatched(copy.key, watched: watched) }
                            failed = ok ? 0 : failed + 1
                            out.append((copy: copy, ok: ok))
                        }
                        return out
                    }
                }
                var all: [(copy: Copy, ok: Bool)] = []
                for await some in group { all += some }
                return all
            }
            let took = Set(answers.filter(\.ok).map(\.copy.key))
            self.drop { took.contains($0.ratingKey) }
            self.keep(answers.filter { !$0.ok }.map(\.copy), watched: watched)
        }
    }

    /// The servers' copies of these episodes that are not yet as they should be. An episode's own
    /// copy is told even when its server does not list it now, so that one can be held.
    private func unlike(_ titles: [WatchedTitle], watched: Bool) async -> [Copy] {
        let library = host.library()
        let session = host.session
        var lists: [String: [ServerItem]] = [:]
        for show in Set(titles.compactMap { $0.episode?.showKey }) {
            let shows = Set([show] + library.others(of: show, isMovie: false).map(\.ratingKey))
            await withTaskGroup(of: (String, [ServerItem]?).self) { group in
                for key in shows {
                    group.addTask { (key, await session(ServerRef.tag(of: key))?.episodes(showKey: key)) }
                }
                for await (key, items) in group { lists[key] = items }
            }
        }
        var out: [Copy] = []
        for title in titles {
            let own = Copy(key: title.key, durationMs: title.durationMs, checksLength: title.checksLength)
            guard let episode = title.episode else {
                out += await copies(title, remember: false)
                continue
            }
            let shows = [episode.showKey] + library.others(of: episode.showKey, isMovie: false).map(\.ratingKey)
            for show in shows {
                let hits = (lists[show] ?? []).filter { $0.season == episode.season && $0.episode == episode.number }
                guard hits.count == 1 else {
                    if show == episode.showKey { out.append(own) }
                    continue
                }
                let hit = hits[0]
                let differs = watched ? hit.viewCount == 0 || hit.viewOffsetMs > 0 : hit.viewCount > 0 || hit.viewOffsetMs > 0
                if differs { out.append(Copy(key: hit.ratingKey, durationMs: hit.durationMs, checksLength: true)) }
            }
        }
        return out
    }

    private func line(_ key: String, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        line([key], work)
    }

    /// Runs `work` after everything already asked for about any of `keys`.
    private func line(_ keys: [String], _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        nextId += 1
        let id = nextId
        let before = keys.compactMap { tails[$0]?.task }
        let task = Task { @MainActor [weak self] in
            for earlier in before { await earlier.value }
            await work()
            guard let self else { return }
            for key in keys where self.tails[key]?.id == id {
                self.tails[key] = nil
                self.reports[key] = nil
            }
        }
        for key in keys { tails[key] = (id, task) }
        return task
    }

    private func send(_ title: WatchedTitle, state: String, positionMs: Int64, durationMs: Int64) async {
        let stopped = state == "stopped"
        let watched = stopped && WatchRules.isWatched(positionMs: positionMs, durationMs: durationMs)
        let all = await copies(title, remember: true)
        let sameLength = all.filter {
            !$0.checksLength || WatchRules.sameLength(playingMs: durationMs, serverMs: $0.durationMs)
        }
        let positionCounts = Set(sameLength.map(\.key))
        let answers = await tell(watched ? all : sameLength) { copy, session in
            guard positionCounts.contains(copy.key) else { return await session.markWatched(copy.key, watched: true) }
            guard await session.timeline(copy.key, state: state, positionMs: positionMs, durationMs: durationMs) else { return false }
            if watched { _ = await session.markWatched(copy.key, watched: true) }
            return true
        }
        guard stopped else { return }
        others[title.key] = nil
        for (copy, ok) in answers {
            if ok {
                release(copy.key)
            } else if positionCounts.contains(copy.key) {
                keep(copy.key, positionMs, durationMs, watched: nil)
            } else {
                keep(copy.key, 0, copy.durationMs, watched: true)
            }
        }
    }

    /// Tells every copy's server at once. A server that does not answer holds up none of the others.
    private func tell(_ copies: [Copy], _ say: @escaping @Sendable (Copy, TaggedSession) async -> Bool) async -> [(Copy, Bool)] {
        let session = host.session
        return await withTaskGroup(of: (Copy, Bool).self) { group in
            for copy in copies {
                group.addTask {
                    guard let server = await session(ServerRef.tag(of: copy.key)) else { return (copy, false) }
                    return (copy, await say(copy, server))
                }
            }
            var out: [(Copy, Bool)] = []
            for await answer in group { out.append(answer) }
            return out
        }
    }

    /// The title's own copy, then every other server's. Only a playback remembers them, until its
    /// stop: a mark made from a title's page has no end that would let go of them again.
    private func copies(_ title: WatchedTitle, remember: Bool) async -> [Copy] {
        let own = Copy(key: title.key, durationMs: title.durationMs, checksLength: title.checksLength)
        let library = host.library()
        guard library.servers.count > 1 else { return [own] }
        if let known = others[title.key] { return [own] + known }
        guard let episode = title.episode else {
            let found = library.others(of: title.key, isMovie: true)
                .map { Copy(key: $0.ratingKey, durationMs: $0.durationMs, checksLength: true) }
            if remember { others[title.key] = found }
            return [own] + found
        }
        let session = host.session
        let shows = library.others(of: episode.showKey, isMovie: false).map(\.ratingKey)
        let answers: [(answered: Bool, copy: Copy?)] = await withTaskGroup(of: (answered: Bool, copy: Copy?).self) { group in
            for show in shows {
                group.addTask {
                    guard let list = await session(ServerRef.tag(of: show))?.episodes(showKey: show) else { return (false, nil) }
                    let hits = list.filter { $0.season == episode.season && $0.episode == episode.number }
                    guard hits.count == 1 else { return (true, nil) }
                    return (true, Copy(key: hits[0].ratingKey, durationMs: hits[0].durationMs, checksLength: true))
                }
            }
            var out: [(answered: Bool, copy: Copy?)] = []
            for await answer in group { out.append(answer) }
            return out
        }
        let found = answers.compactMap(\.copy)
        // A server that did not answer is asked again with the next report.
        if remember && answers.allSatisfy(\.answered) { others[title.key] = found }
        return [own] + found
    }

    // MARK: Reports held for later

    private func keep(_ key: String, _ positionMs: Int64, _ durationMs: Int64, watched: Bool?) {
        guard let serverId = host.serverIds()[ServerRef.tag(of: key)] else { return }
        pending = PendingReports.add(pending, PendingReports.Report(
            serverId: serverId, ratingKey: key, positionMs: positionMs, durationMs: durationMs, watched: watched, atMs: host.nowMs()))
        host.save(pending)
    }

    /// Several marks held at once, saved once.
    private func keep(_ copies: [Copy], watched: Bool) {
        let ids = host.serverIds()
        let now = host.nowMs()
        let reports = copies.compactMap { copy in
            ids[ServerRef.tag(of: copy.key)].map {
                PendingReports.Report(serverId: $0, ratingKey: copy.key, positionMs: 0, durationMs: copy.durationMs, watched: watched, atMs: now)
            }
        }
        guard !reports.isEmpty else { return }
        pending = reports.reduce(pending, PendingReports.add)
        host.save(pending)
    }

    private func release(_ key: String) { drop { $0.ratingKey == key } }

    private func drop(_ gone: (PendingReports.Report) -> Bool) {
        let left = pending.filter { !gone($0) }
        guard left.count != pending.count else { return }
        pending = left
        host.save(left)
    }

    /// Sends what could not be sent before, unless the server has seen the title since. `seenSec`
    /// says when that was, by global key. A report for a server no longer set up goes; one for a
    /// server that does not answer stays, and holds up no other server's.
    func sendPending(seenSec: (String) -> Int64) async {
        let ids = host.serverIds()
        guard !pending.isEmpty, !ids.isEmpty else { return }
        let now = host.nowMs()
        drop { ids[ServerRef.tag(of: $0.ratingKey)] != $0.serverId
            || PendingReports.isStale($0, serverSeenSec: seenSec($0.ratingKey), nowMs: now) }
        let held = pending
        let session = host.session
        let sent: [PendingReports.Report] = await withTaskGroup(of: [PendingReports.Report].self) { group in
            for (tag, reports) in Dictionary(grouping: held, by: { ServerRef.tag(of: $0.ratingKey) }) {
                group.addTask {
                    guard let server = await session(tag) else { return [] }
                    var done: [PendingReports.Report] = []
                    for r in reports {
                        let ok = if let watched = r.watched {
                            await server.markWatched(r.ratingKey, watched: watched)
                        } else {
                            await server.timeline(r.ratingKey, state: "stopped", positionMs: r.positionMs, durationMs: r.durationMs)
                        }
                        if ok { done.append(r) }
                    }
                    return done
                }
            }
            var out: [PendingReports.Report] = []
            for await done in group { out += done }
            return out
        }
        // Only the very reports sent: one made while these were going out stays.
        drop { sent.contains($0) }
    }
}

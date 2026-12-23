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
///
/// Every report belongs to the account in use when it was made (`Account`). When the profile changes
/// before it is sent, it is never sent to the next one's account: a stop or a mark is held for the
/// account it was made for. When that account's sign-in ends (`accountEnded`), what was not sent
/// yet is let go: the next person can sign in to the same server, where its titles have the same keys.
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
        /// Changes the reports held for an account that is not the one in use now.
        var amend: @MainActor (_ owner: String, _ change: ([PendingReports.Report]) -> [PendingReports.Report]) -> Void = { _, _ in }
    }

    fileprivate struct Copy: Sendable {
        let key: String
        let durationMs: Int64
        let checksLength: Bool
    }

    /// The account a report was made for, and what was known of its servers then. A player keeps the
    /// one it started with (`accountNow`).
    struct Account: Sendable {
        fileprivate let owner: String
        fileprivate let library: MultiServerLibrary
        fileprivate let serverIds: [String: String]
        /// The other servers' copies already found, when the title is playing.
        fileprivate let known: [Copy]?
        /// How many sign-ins had ended by then.
        fileprivate let ends: [String: Int]
    }

    private let host: Host
    /// Whose servers are in use now, as `reset` named it.
    private var owner = ""
    /// Watch state a server has not taken yet.
    private(set) var pending: [PendingReports.Report] = []
    /// The last thing under way for each title, and how many reports it has had.
    private var tails: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var reports: [String: Int] = [:]
    private var nextId = 0
    /// Other servers' copies of what is playing now, looked up once per playback.
    private var others: [String: [Copy]] = [:]
    /// How often a sign-in ended, by kind of server and owner.
    private var ends: [String: Int] = [:]

    init(_ host: Host) { self.host = host }

    /// Another profile or another account: what was found for the last one is not this one's.
    /// What is still on its way for the last one stays its own.
    func reset(pending: [PendingReports.Report], owner: String = "") {
        self.pending = pending
        self.owner = owner
        others = [:]
    }

    /// A sign-in ended: signed out of, or another account or server took its place. Nothing made for
    /// it is sent or held any more. `owner` when it is not the one in use now.
    func accountEnded(_ kind: ServerKind, owner of: String? = nil) {
        let owner = of ?? self.owner
        ends[Self.endKey(kind, owner), default: 0] += 1
        guard owner == self.owner else {
            host.amend(owner) { held in held.filter { !Self.isOf([kind], $0.ratingKey) } }
            return
        }
        others = [:]
        keepOnly(pending.filter { !Self.isOf([kind], $0.ratingKey) })
    }

    private nonisolated static func endKey(_ kind: ServerKind, _ owner: String) -> String { kind.id + "|" + owner }

    /// Whether a title is on a server of one of these kinds.
    private nonisolated static func isOf(_ kinds: Set<ServerKind>, _ key: String) -> Bool {
        ServerKind.ofTag(ServerRef.tag(of: key)).map(kinds.contains) ?? false
    }

    /// The kinds of server whose sign-in ended since the report was made.
    private func ended(_ from: Account) -> Set<ServerKind> {
        Set(ServerKind.allCases.filter {
            let key = Self.endKey($0, from.owner)
            return ends[key, default: 0] != from.ends[key, default: 0]
        })
    }

    /// The account in use now, for a playback to report as until it ends.
    func accountNow() -> Account { from() }

    private func from(_ key: String? = nil) -> Account {
        Account(owner: owner, library: host.library(), serverIds: host.serverIds(), known: key.flatMap { others[$0] }, ends: ends)
    }

    /// The account a playback started with. While it is still signed in, what is known of its servers is
    /// read anew; another server signed in to as someone else since is still not told.
    private func from(_ key: String, as account: Account?) -> Account {
        let now = from(key)
        guard let account else { return now }
        guard isCurrent(account), !Self.isOf(ended(account), key) else { return account }
        return Account(owner: now.owner, library: now.library, serverIds: now.serverIds, known: now.known, ends: account.ends)
    }

    private func isCurrent(_ from: Account) -> Bool { from.owner == owner }

    /// The same owner with the same sign-ins: what is known now is still about the report's servers.
    private func isSame(_ from: Account) -> Bool { isCurrent(from) && ended(from).isEmpty }

    private func isOpen(_ tag: String, _ from: Account) -> Bool {
        isCurrent(from) && !(ServerKind.ofTag(tag).map(ended(from).contains) ?? false)
    }

    /// The session for a server's tag, or nil when it does not answer or belongs to another account by now.
    private func reach(_ tag: String, _ from: Account) async -> TaggedSession? {
        guard isOpen(tag, from) else { return nil }
        let found = await host.session(tag)
        return isOpen(tag, from) ? found : nil
    }

    /// `state` is "playing", "paused" or "stopped". The report takes its place in line before this returns.
    /// `account` is the one the playback started with; nil for the one in use now.
    @discardableResult
    func report(_ title: WatchedTitle, state: String, positionMs: Int64, durationMs: Int64, as account: Account? = nil) -> Task<Void, Never> {
        let number = (reports[title.key] ?? 0) + 1
        reports[title.key] = number
        let from = self.from(title.key, as: account)
        return line(title.key) { [weak self] in
            guard let self else { return }
            if state != "stopped" && (self.reports[title.key] != number || !self.isOpen(ServerRef.tag(of: title.key), from)) { return }
            await self.send(title, state: state, positionMs: positionMs, durationMs: durationMs, from)
        }
    }

    @discardableResult
    func mark(_ title: WatchedTitle, watched: Bool) -> Task<Void, Never> {
        let from = self.from(title.key)
        return line(title.key) { [weak self] in
            guard let self else { return }
            let answers = await self.tell(await self.copies(title, remember: false, from), from) { copy, session in
                await session.markWatched(copy.key, watched: watched)
            }
            for (copy, ok) in answers {
                if ok { self.release(copy.key, from) } else { self.keep(copy.key, 0, copy.durationMs, watched: watched, from) }
            }
        }
    }

    /// A season's copies, each server's one after another and every server at once. Once a server
    /// has failed twice running, the rest of its copies are held, not tried one by one. Waits for
    /// anything already asked about those titles, so the last choice is the one that stands.
    @discardableResult
    func markSeason(_ copies: [SeasonCopy], watched: Bool) -> Task<Void, Never> {
        let from = self.from()
        return line(copies.map(\.key)) { [weak self] in
            await self?.send(copies, watched: watched, from)
        }
    }

    /// A season of a show opened from a server, on every server that has it. Each server's episodes
    /// are read once, and only those not yet as asked are sent, as `markSeason` sends them.
    @discardableResult
    func markAll(_ titles: [WatchedTitle], watched: Bool) -> Task<Void, Never> {
        let from = self.from()
        return line(titles.map(\.key)) { [weak self] in
            guard let self else { return }
            await self.send(await self.unlike(titles, watched: watched, from), watched: watched, from)
        }
    }

    private func send(_ copies: [SeasonCopy], watched: Bool, _ from: Account) async {
        let byServer = Dictionary(grouping: copies) { ServerRef.tag(of: $0.key) }
        let answers: [(SeasonCopy, Bool)] = await withTaskGroup(of: [(SeasonCopy, Bool)].self) { group in
            for (tag, list) in byServer {
                group.addTask {
                    let server = await self.reach(tag, from)
                    var failures = 0
                    var out: [(SeasonCopy, Bool)] = []
                    for copy in list {
                        var ok = false
                        if let server, failures < SeasonMarking.failuresBeforeHolding {
                            ok = await server.markWatched(copy.key, watched: watched)
                        }
                        failures = ok ? 0 : failures + 1
                        out.append((copy, ok))
                    }
                    return out
                }
            }
            var out: [(SeasonCopy, Bool)] = []
            for await part in group { out += part }
            return out
        }
        let took = Set(answers.filter(\.1).map(\.0.key))
        drop(from) { took.contains($0.ratingKey) }
        let ids = self.ids(from), now = host.nowMs()
        // Held together, so they are saved once.
        hold(answers.filter { !$0.1 }.compactMap { copy, _ in
            ids[ServerRef.tag(of: copy.key)].map {
                PendingReports.Report(serverId: $0, ratingKey: copy.key, positionMs: 0, durationMs: copy.durationMs, watched: watched, atMs: now)
            }
        }, from)
    }

    /// The servers' copies of these episodes that are not yet as they should be. An episode's own
    /// copy is told even when its server does not list it now, so that one can be held.
    private func unlike(_ titles: [WatchedTitle], watched: Bool, _ from: Account) async -> [SeasonCopy] {
        let library = isSame(from) ? host.library() : from.library
        var lists: [String: [ServerItem]] = [:]
        for show in Set(titles.compactMap { $0.episode?.showKey }) {
            let shows = Set([show] + library.others(of: show, isMovie: false).map(\.ratingKey))
            await withTaskGroup(of: (String, [ServerItem]?).self) { group in
                for key in shows {
                    group.addTask { (key, await self.reach(ServerRef.tag(of: key), from)?.episodes(showKey: key)) }
                }
                for await (key, items) in group { lists[key] = items }
            }
        }
        var out: [SeasonCopy] = []
        for title in titles {
            let own = SeasonCopy(key: title.key, durationMs: title.durationMs, positionMs: 0, watched: !watched)
            guard let episode = title.episode else {
                out += await copies(title, remember: false, from).map {
                    SeasonCopy(key: $0.key, durationMs: $0.durationMs, positionMs: 0, watched: !watched)
                }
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
                out.append(SeasonCopy(key: hit.ratingKey, durationMs: hit.durationMs, positionMs: hit.viewOffsetMs,
                                      watched: hit.viewCount > 0))
            }
        }
        return SeasonMarking.toSend(out, watched: watched)
    }

    /// Runs `work` after everything already asked for about `key`.
    private func line(_ key: String, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        line([key], work)
    }

    /// Runs `work` after everything already asked for about any of `keys`.
    private func line(_ keys: [String], _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        nextId += 1
        let id = nextId
        let keys = Array(Set(keys))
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

    private func send(_ title: WatchedTitle, state: String, positionMs: Int64, durationMs: Int64, _ from: Account) async {
        let stopped = state == "stopped"
        let watched = stopped && WatchRules.isWatched(positionMs: positionMs, durationMs: durationMs)
        let all = await copies(title, remember: true, from)
        let sameLength = all.filter {
            !$0.checksLength || WatchRules.sameLength(playingMs: durationMs, serverMs: $0.durationMs)
        }
        let positionCounts = Set(sameLength.map(\.key))
        let answers = await tell(watched ? all : sameLength, from) { copy, session in
            guard positionCounts.contains(copy.key) else { return await session.markWatched(copy.key, watched: true) }
            guard await session.timeline(copy.key, state: state, positionMs: positionMs, durationMs: durationMs) else { return false }
            if watched { _ = await session.markWatched(copy.key, watched: true) }
            return true
        }
        guard stopped else { return }
        if isCurrent(from) { others[title.key] = nil }
        for (copy, ok) in answers {
            if ok {
                release(copy.key, from)
            } else if positionCounts.contains(copy.key) {
                keep(copy.key, positionMs, durationMs, watched: nil, from)
            } else {
                keep(copy.key, 0, copy.durationMs, watched: true, from)
            }
        }
    }

    /// Tells every copy's server at once. A server that does not answer holds up none of the others.
    private func tell(_ copies: [Copy], _ from: Account, _ say: @escaping @Sendable (Copy, TaggedSession) async -> Bool) async -> [(Copy, Bool)] {
        await withTaskGroup(of: (Copy, Bool).self) { group in
            for copy in copies {
                group.addTask {
                    guard let server = await self.reach(ServerRef.tag(of: copy.key), from) else { return (copy, false) }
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
    private func copies(_ title: WatchedTitle, remember: Bool, _ from: Account) async -> [Copy] {
        let own = Copy(key: title.key, durationMs: title.durationMs, checksLength: title.checksLength)
        let library = isSame(from) ? host.library() : from.library
        guard library.servers.count > 1 else { return [own] }
        if let known = isSame(from) ? others[title.key] : from.known { return [own] + known }
        guard let episode = title.episode else {
            let found = library.others(of: title.key, isMovie: true)
                .map { Copy(key: $0.ratingKey, durationMs: $0.durationMs, checksLength: true) }
            if remember && isSame(from) { others[title.key] = found }
            return [own] + found
        }
        let shows = library.others(of: episode.showKey, isMovie: false).map(\.ratingKey)
        let answers: [(answered: Bool, copy: Copy?)] = await withTaskGroup(of: (answered: Bool, copy: Copy?).self) { group in
            for show in shows {
                group.addTask {
                    guard let list = await self.reach(ServerRef.tag(of: show), from)?.episodes(showKey: show) else { return (false, nil) }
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
        if remember && isSame(from) && answers.allSatisfy(\.answered) { others[title.key] = found }
        return [own] + found
    }

    // MARK: Reports held for later

    /// The ids reports are filed under: what is signed in now, or what was for another account.
    private func ids(_ from: Account) -> [String: String] { isCurrent(from) ? host.serverIds() : from.serverIds }

    private func hold(_ made: [PendingReports.Report], _ from: Account) {
        // Nothing is kept for an account that signed out meanwhile.
        let gone = ended(from)
        let reports = made.filter { !Self.isOf(gone, $0.ratingKey) }
        guard !reports.isEmpty else { return }
        guard isCurrent(from) else {
            host.amend(from.owner) { reports.reduce($0, PendingReports.add) }
            return
        }
        pending = reports.reduce(pending, PendingReports.add)
        host.save(pending)
    }

    private func keep(_ key: String, _ positionMs: Int64, _ durationMs: Int64, watched: Bool?, _ from: Account) {
        guard let serverId = ids(from)[ServerRef.tag(of: key)] else { return }
        hold([PendingReports.Report(serverId: serverId, ratingKey: key, positionMs: positionMs, durationMs: durationMs,
                                    watched: watched, atMs: host.nowMs())], from)
    }

    private func release(_ key: String, _ from: Account) { drop(from) { $0.ratingKey == key } }

    private func drop(_ from: Account, _ gone: (PendingReports.Report) -> Bool) {
        // What the next account holds is not this one's to let go.
        let left = ended(from)
        guard isCurrent(from) else {
            host.amend(from.owner) { held in held.filter { Self.isOf(left, $0.ratingKey) || !gone($0) } }
            return
        }
        keepOnly(pending.filter { Self.isOf(left, $0.ratingKey) || !gone($0) })
    }

    private func keepOnly(_ left: [PendingReports.Report]) {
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
        let from = self.from()
        drop(from) { ids[ServerRef.tag(of: $0.ratingKey)] != $0.serverId
            || PendingReports.isStale($0, serverSeenSec: seenSec($0.ratingKey), nowMs: now) }
        let held = pending
        let sent: [PendingReports.Report] = await withTaskGroup(of: [PendingReports.Report].self) { group in
            for (tag, reports) in Dictionary(grouping: held, by: { ServerRef.tag(of: $0.ratingKey) }) {
                group.addTask {
                    guard let server = await self.reach(tag, from) else { return [] }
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
        drop(from) { sent.contains($0) }
    }
}

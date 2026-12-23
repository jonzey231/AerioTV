// What the servers are told while a title is watched: every server that has it, in order, with
// nothing after a stop, and what is held when one does not answer (Android MediaServerWatch).

import Foundation

/// A `ServerWatch` over made-up servers.
@MainActor private final class WatchRig {
    let servers: [String: FakeServer]
    var library = MultiServerLibrary()
    var ids: [String: String]
    var now: Int64 = 1_000_000
    var saved: [[PendingReports.Report]] = []
    /// What is held for the accounts not in use, by owner.
    var heldFor: [String: [PendingReports.Report]] = [:]
    /// Runs while a server is being reached.
    var reaching: () -> Void = {}
    /// Servers that cannot be reached at all.
    var unreachable = Set<String>()
    lazy var watch = ServerWatch(ServerWatch.Host(
        library: { self.library },
        session: { tag in
            self.reaching()
            return self.unreachable.contains(tag) ? nil : self.servers[tag].map { TaggedSession($0) }
        },
        serverIds: { self.ids },
        nowMs: { self.now },
        save: { self.saved.append($0) },
        amend: { owner, change in self.heldFor[owner] = change(self.heldFor[owner] ?? []) }))

    init(_ servers: [FakeServer]) async {
        self.servers = Dictionary(uniqueKeysWithValues: servers.map { (TaggedSession($0).tag, $0) })
        ids = Dictionary(uniqueKeysWithValues: servers.map { (TaggedSession($0).tag, $0.serverId) })
        library = await libraryOf(servers)
        servers.forEach { $0.clearCalls() }
    }
}

/// Another profile comes into use while the last one's reports are still on their way: they are its
/// own, so none is sent to the new one's account or held under it.
@MainActor private func profileSwitchTests() async {
    let minute: Int64 = 60_000
    let gate = Gate(2), asked = Counter()
    let server = FakeServer(movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "6")], shows: [aShow("9", tmdb: "77")],
                            episodes: ["9": (1...3).map { anEpisode("9\($0)", of: "9", 1, $0) }],
                            delay: { if $0 == "playing 1 1" { asked.bump(); await gate.arrive() } })
    let rig = await WatchRig([server])
    let film = WatchedTitle(aMovie("1", tmdb: "5")), other = WatchedTitle(aMovie("2", tmdb: "6"))
    let season = (1...3).map { SeasonCopy(key: "9\($0)", durationMs: 100 * minute, positionMs: 0, watched: false) }

    let under = rig.watch.report(film, state: "playing", positionMs: 1, durationMs: 100 * minute)
    for _ in 0..<2_000 where asked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    let late = [
        rig.watch.report(film, state: "paused", positionMs: 2, durationMs: 100 * minute),
        rig.watch.report(film, state: "stopped", positionMs: 3, durationMs: 100 * minute),
        rig.watch.mark(other, watched: true),
        rig.watch.markSeason(season, watched: true),
    ]
    rig.watch.reset(pending: [], owner: "@prof:b")
    rig.ids = [:]
    await gate.arrive()
    for task in [under] + late { await task.value }
    eq(server.calls, ["playing 1 1"], "nothing goes to the next profile's account")
    check(rig.watch.pending.isEmpty && rig.saved.isEmpty, "nor is held under it")
    let held = (rig.heldFor[""] ?? []).sorted { $0.ratingKey < $1.ratingKey }
    eq(held.map(\.ratingKey), ["1", "2", "91", "92", "93"], "the stop and the marks wait for the profile they are of")
    eq(held.first, PendingReports.Report(serverId: "srv", ratingKey: "1", positionMs: 3, durationMs: 100 * minute, watched: nil, atMs: rig.now),
       "where it was left, not where it was paused")
    eq(rig.heldFor.count, 1, "and for no other")

    // The switch comes while the server is being reached.
    rig.watch.reset(pending: [], owner: "")
    rig.ids = ["plex": "srv"]
    rig.heldFor = [:]
    server.clearCalls()
    rig.reaching = { rig.watch.reset(pending: [], owner: "@prof:b") }
    await rig.watch.report(film, state: "stopped", positionMs: 4, durationMs: 100 * minute).value
    check(server.calls.isEmpty && rig.heldFor[""]?.map(\.positionMs) == [4], "a server that answers for the next profile is not told")
    rig.reaching = {}

    // Back again: what was held is sent, to the account it is of.
    rig.watch.reset(pending: rig.heldFor[""] ?? [], owner: "")
    await rig.watch.sendPending { _ in 0 }
    eq(server.calls, ["stopped 1 4"], "sent once its profile is back")
    eq(rig.watch.pending, [], "and let go")

    // One that got through before the switch lets go of what was held for its own profile.
    let door = Gate(2), knocked = Counter()
    let slow = FakeServer(movies: [aMovie("1", tmdb: "5")], delay: { if $0.hasPrefix("stopped") { knocked.bump(); await door.arrive() } })
    let two = await WatchRig([slow])
    let old = PendingReports.Report(serverId: "srv", ratingKey: "1", positionMs: 1, durationMs: 1, watched: nil, atMs: two.now)
    two.heldFor[""] = [old]
    two.watch.reset(pending: [old], owner: "")
    let sending = Task { await two.watch.sendPending { _ in 0 } }
    for _ in 0..<2_000 where knocked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    two.watch.reset(pending: [], owner: "@prof:b")
    await door.arrive()
    await sending.value
    eq(two.heldFor[""], [], "sent before the switch, let go after it")
    check(two.saved.isEmpty, "the next profile's own are left alone")
}

/// Someone signs out while their updates are on their way or held, and the next person signs in to
/// the same server: its titles have the same keys, and none of those updates may reach them.
@MainActor private func signOutTests(_ kind: ServerKind) async {
    let minute: Int64 = 60_000
    let plex = kind == .plex, tag = plex ? "plex" : "\(kind.id)-a1", id = plex ? "srv" : tag
    let name = kind.label
    func key(_ n: String) -> String { ServerRef.global(tag: tag, n) }
    let film = WatchedTitle(aMovie(key("1"), tmdb: "5")), other = WatchedTitle(aMovie(key("2"), tmdb: "6"))
    func server(_ delay: @escaping @Sendable (String) async -> Void = { _ in }) -> FakeServer {
        FakeServer(kind, id: id, movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "6")], delay: delay)
    }

    // Held while the server was away.
    let calm = server()
    let held = await WatchRig([calm])
    held.unreachable = [tag]
    await held.watch.report(film, state: "stopped", positionMs: 5, durationMs: 100 * minute).value
    await held.watch.mark(other, watched: true).value
    eq(held.watch.pending.count, 2, "\(name): held while the server is away")
    held.watch.accountEnded(kind)
    eq(held.saved.last, [], "\(name): let go with the sign-in, and saved so")
    held.unreachable = []
    await held.watch.sendPending { _ in 0 }
    eq(calm.calls, [], "\(name): the next person's account hears nothing of it")
    await held.watch.report(film, state: "stopped", positionMs: 6, durationMs: 100 * minute).value
    eq(calm.calls, ["stopped 1 6"], "\(name): and their own is sent")

    // On its way when they sign out; the rest waits behind it.
    let gate = Gate(2), asked = Counter()
    let slow = server { if $0 == "stopped 1 7" { asked.bump(); await gate.arrive() } }
    let rig = await WatchRig([slow])
    slow.setSilent(true)
    let first = rig.watch.report(film, state: "stopped", positionMs: 7, durationMs: 100 * minute)
    for _ in 0..<2_000 where asked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    let late = [rig.watch.report(film, state: "stopped", positionMs: 8, durationMs: 100 * minute), rig.watch.mark(film, watched: true)]
    rig.watch.accountEnded(kind)
    await gate.arrive()
    for task in [first] + late { await task.value }
    eq(slow.calls, ["stopped 1 7"], "\(name): what waited is not sent")
    check(rig.watch.pending.isEmpty && rig.saved.isEmpty, "\(name): and nothing is held for the next person")

    // The sign-out comes while the server is being reached.
    slow.setSilent(false); slow.clearCalls()
    rig.reaching = { rig.watch.accountEnded(kind) }
    await rig.watch.report(film, state: "stopped", positionMs: 9, durationMs: 100 * minute).value
    check(slow.calls.isEmpty && rig.watch.pending.isEmpty, "\(name): nor sent once the server answers")
    rig.reaching = {}

    // A title still open in the player when its account signs out.
    let account = rig.watch.accountNow()
    await rig.watch.report(film, state: "playing", positionMs: 10, durationMs: 100 * minute, as: account).value
    rig.watch.accountEnded(kind)
    await rig.watch.report(film, state: "playing", positionMs: 11, durationMs: 100 * minute, as: account).value
    await rig.watch.report(film, state: "stopped", positionMs: 12, durationMs: 100 * minute, as: account).value
    check(slow.calls == ["playing 1 10"] && rig.watch.pending.isEmpty, "\(name): the player reports for no one else")

    // One that got through does not let go of what the next person holds.
    let door = Gate(2), knocked = Counter()
    let busy = server { if $0 == "stopped 1 13" { knocked.bump(); await door.arrive() } }
    let two = await WatchRig([busy])
    let sending = two.watch.report(film, state: "stopped", positionMs: 13, durationMs: 100 * minute)
    for _ in 0..<2_000 where knocked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    two.watch.accountEnded(kind)
    let theirs = PendingReports.Report(serverId: id, ratingKey: film.key, positionMs: 1, durationMs: 1, watched: nil, atMs: two.now)
    two.watch.reset(pending: [theirs])
    await door.arrive()
    await sending.value
    eq(two.watch.pending, [theirs], "\(name): the next person's own stays held")

    // Another profile's sign-in is replaced while this one is in use.
    two.heldFor["@prof:b"] = [theirs]
    two.watch.accountEnded(kind, owner: "@prof:b")
    check(two.heldFor["@prof:b"] == [] && two.watch.pending == [theirs], "\(name): only that profile's are let go")
}

/// Signing out of one server leaves what is held for, and told to, the others.
@MainActor private func oneOfTwoSignOutTests() async {
    let minute: Int64 = 60_000
    let gate = Gate(2), asked = Counter()
    let plex = FakeServer(movies: [aMovie("1", tmdb: "5")], delay: { if $0 == "playing 1 1" { asked.bump(); await gate.arrive() } })
    let emby = FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5"), aMovie("51", tmdb: "6")])
    let rig = await WatchRig([plex, emby])
    let film = WatchedTitle(aMovie("1", tmdb: "5"))
    rig.unreachable = ["plex", "emby-a1"]
    await rig.watch.mark(film, watched: true).value
    eq(rig.watch.pending.count, 2, "held for both")
    rig.watch.accountEnded(.plex)
    eq(rig.watch.pending.map(\.ratingKey), ["emby-a1:50"], "the other server's stays held")

    // A title open in the player on Plex while Emby is signed in to as someone else.
    rig.unreachable = []
    rig.watch.reset(pending: [])
    let account = rig.watch.accountNow()
    rig.watch.accountEnded(.emby)
    emby.clearCalls()
    await rig.watch.report(film, state: "playing", positionMs: 3, durationMs: 100 * minute, as: account).value
    await rig.watch.report(film, state: "stopped", positionMs: 4, durationMs: 100 * minute, as: account).value
    eq(plex.calls.suffix(2), ["playing 1 3", "stopped 1 4"], "Plex is still told")
    check(emby.calls.isEmpty && rig.watch.pending.isEmpty, "the next person on Emby is not")

    // Plex's key 1 is another title once another server takes its place: its copy on Emby is not told.
    rig.unreachable = []
    rig.watch.reset(pending: [])
    let playing = rig.watch.report(film, state: "playing", positionMs: 1, durationMs: 100 * minute)
    for _ in 0..<2_000 where asked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    let stop = rig.watch.report(film, state: "stopped", positionMs: 2, durationMs: 100 * minute)
    rig.watch.accountEnded(.plex)
    rig.library = await libraryOf([FakeServer(movies: [aMovie("1", tmdb: "6")]), emby])
    await gate.arrive()
    await playing.value; await stop.value
    check(!plex.calls.contains("stopped 1 2"), "Plex, signed out of, is not told")
    check(emby.calls.contains("stopped 50 2") && !emby.calls.contains { $0.contains(" 51") }, "Emby still is, of the title that played")
}

@MainActor func serverWatchTests() async {
    await profileSwitchTests()
    for kind in ServerKind.allCases { await signOutTests(kind) }
    await oneOfTwoSignOutTests()
    let minute: Int64 = 60_000

    // MARK: One server costs exactly what it did

    let plex = FakeServer(movies: [aMovie("1", tmdb: "5")], shows: [aShow("9", tmdb: "77")], episodes: ["9": [anEpisode("91", of: "9", 1, 1)]])
    let one = await WatchRig([plex])
    let film = WatchedTitle(aMovie("1", tmdb: "5"))
    await one.watch.report(film, state: "playing", positionMs: 10, durationMs: 100 * minute).value
    await one.watch.report(film, state: "paused", positionMs: 20, durationMs: 100 * minute).value
    await one.watch.report(film, state: "stopped", positionMs: 30, durationMs: 100 * minute).value
    eq(plex.calls, ["playing 1 10", "paused 1 20", "stopped 1 30"], "one call a report")
    plex.clearCalls()
    await one.watch.report(film, state: "stopped", positionMs: 95 * minute, durationMs: 100 * minute).value
    eq(plex.calls, ["stopped 1 \(95 * minute)", "watched 1"], "a stop near the end also marks it watched")
    plex.clearCalls()
    await one.watch.report(WatchedTitle(anEpisode("91", of: "9", 1, 1)), state: "playing", positionMs: 1, durationMs: 40 * minute).value
    eq(plex.calls, ["playing 91 1"], "an episode asks nothing extra")
    eq(one.saved.count, 0, "nothing is held")
    plex.clearCalls()
    let copy = WatchedTitle(key: "1", durationMs: 100 * minute, checksLength: true)
    await one.watch.report(copy, state: "playing", positionMs: 5, durationMs: 60 * minute).value
    eq(plex.calls, [], "a playlist file of another length says nothing about where")
    await one.watch.report(copy, state: "stopped", positionMs: 59 * minute, durationMs: 60 * minute).value
    eq(plex.calls, ["watched 1"], "only that it was watched")

    // MARK: Every server that has the title

    let emby = FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5"), aMovie("51", tmdb: "6", minutes: 200)],
                          shows: [aShow("60", tmdb: "77"), aShow("70", tmdb: "78")],
                          episodes: ["60": [anEpisode("61", of: "60", 1, 1), anEpisode("62", of: "60", 1, 2), anEpisode("63", of: "60", 1, 3), anEpisode("64", of: "60", 1, 3)]])
    let plex2 = FakeServer(movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "6"), aMovie("3")], shows: [aShow("9", tmdb: "77")])
    let two = await WatchRig([plex2, emby])
    await two.watch.report(film, state: "playing", positionMs: 10, durationMs: 100 * minute).value
    eq(plex2.calls, ["playing 1 10"], "the title's own server")
    eq(emby.calls, ["playing 50 10"], "and the other, under its own key")
    await two.watch.report(film, state: "stopped", positionMs: 95 * minute, durationMs: 100 * minute).value
    eq(emby.calls.suffix(2), ["stopped 50 \(95 * minute)", "watched 50"], "both are told it was watched")
    plex2.clearCalls(); emby.clearCalls()
    let long = WatchedTitle(aMovie("2", tmdb: "6"))
    await two.watch.report(long, state: "playing", positionMs: 10, durationMs: 100 * minute).value
    eq(emby.calls, [], "a copy of another length is not told where")
    await two.watch.report(long, state: "stopped", positionMs: 95 * minute, durationMs: 100 * minute).value
    eq(emby.calls, ["watched 51"], "but is told it was watched")
    plex2.clearCalls(); emby.clearCalls()
    await two.watch.report(WatchedTitle(aMovie("3")), state: "playing", positionMs: 10, durationMs: 100 * minute).value
    check(emby.calls.isEmpty && plex2.calls == ["playing 3 10"], "a title only one server has goes to it alone")

    plex2.clearCalls(); emby.clearCalls()
    let first = WatchedTitle(anEpisode("91", of: "9", 1, 1))
    await two.watch.report(first, state: "playing", positionMs: 10, durationMs: 40 * minute).value
    await two.watch.report(first, state: "playing", positionMs: 20, durationMs: 40 * minute).value
    eq(emby.calls, ["episodes 60", "playing 61 10", "playing 61 20"], "an episode's other copy is looked for once per playback")
    await two.watch.report(first, state: "stopped", positionMs: 30, durationMs: 40 * minute).value
    emby.clearCalls()
    await two.watch.report(WatchedTitle(anEpisode("93", of: "9", 1, 3)), state: "playing", positionMs: 10, durationMs: 40 * minute).value
    eq(emby.calls, ["episodes 60"], "a number listed twice is no sure copy")
    emby.clearCalls(); plex2.clearCalls()
    await two.watch.mark(first, watched: true).value
    check(emby.calls == ["episodes 60", "watched 61"] && plex2.calls == ["watched 91"], "a mark goes to both")

    // A server that does not answer the look-up is asked again with the next report.
    emby.clearCalls(); emby.setSilent(true)
    await two.watch.report(first, state: "playing", positionMs: 10, durationMs: 40 * minute).value
    emby.setSilent(false)
    await two.watch.report(first, state: "playing", positionMs: 20, durationMs: 40 * minute).value
    eq(emby.calls, ["episodes 60", "episodes 60", "playing 61 20"], "looked for again once it answers")
    await two.watch.report(first, state: "stopped", positionMs: 30, durationMs: 40 * minute).value

    // MARK: Order

    let gate = Gate(2)
    let asked = Counter()
    let slow = FakeServer(movies: [aMovie("1", tmdb: "5")], delay: { if $0 == "playing 1 1" { asked.bump(); await gate.arrive() } })
    let queue = await WatchRig([slow])
    // The first is under way before the rest are made.
    let under = queue.watch.report(film, state: "playing", positionMs: 1, durationMs: 100 * minute)
    for _ in 0..<2_000 where asked.value == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
    let tasks = [
        under,
        queue.watch.report(film, state: "playing", positionMs: 2, durationMs: 100 * minute),
        queue.watch.report(film, state: "paused", positionMs: 3, durationMs: 100 * minute),
        queue.watch.report(film, state: "stopped", positionMs: 4, durationMs: 100 * minute),
    ]
    await gate.arrive()
    for task in tasks { await task.value }
    eq(slow.calls.first, "playing 1 1", "what was under way finishes")
    eq(slow.calls.last, "stopped 1 4", "nothing follows the stop")
    check(!slow.calls.contains("playing 1 2") && !slow.calls.contains("paused 1 3"), "what was overtaken while waiting is dropped")
    slow.clearCalls()
    let stopThenPlay = [queue.watch.report(film, state: "stopped", positionMs: 5, durationMs: 100 * minute),
                        queue.watch.report(film, state: "playing", positionMs: 6, durationMs: 100 * minute)]
    for task in stopThenPlay { await task.value }
    eq(slow.calls, ["stopped 1 5", "playing 1 6"], "a stop is never dropped, and playing again follows it")

    // MARK: Held reports

    let away = FakeServer(movies: [aMovie("1", tmdb: "5"), aMovie("2", tmdb: "6")])
    let near = FakeServer(.emby, id: "emby-a1", movies: [aMovie("50", tmdb: "5"), aMovie("51", tmdb: "6", minutes: 200)])
    let held = await WatchRig([away, near])
    held.unreachable = ["plex"]
    await held.watch.report(film, state: "playing", positionMs: 10, durationMs: 100 * minute).value
    eq(held.watch.pending, [], "a missed progress report is not held")
    await held.watch.report(film, state: "stopped", positionMs: 30, durationMs: 100 * minute).value
    eq(held.watch.pending, [PendingReports.Report(serverId: "srv", ratingKey: "1", positionMs: 30, durationMs: 100 * minute, watched: nil, atMs: held.now)],
       "a missed stop is held for the server that missed it")
    eq(near.calls, ["playing 50 10", "stopped 50 30"], "the other got it")
    eq(held.saved.last, held.watch.pending, "and it is saved")
    held.unreachable = ["emby-a1"]
    await held.watch.report(long, state: "stopped", positionMs: 95 * minute, durationMs: 100 * minute).value
    eq(held.watch.pending.last, PendingReports.Report(serverId: "emby-a1", ratingKey: "emby-a1:51", positionMs: 0, durationMs: 200 * minute, watched: true, atMs: held.now),
       "a copy of another length is held as watched, under its global key")
    away.setSilent(true)
    await held.watch.mark(long, watched: false).value
    check(held.watch.pending.contains { $0.ratingKey == "2" && $0.watched == false }, "a missed mark is held")
    eq(held.watch.pending.count, 3, "one held report a title and server")

    await held.watch.sendPending { _ in 0 }
    eq(held.watch.pending.count, 3, "servers that still do not answer keep theirs")
    away.setSilent(false); away.clearCalls()
    let before = held.saved.count
    await held.watch.sendPending { _ in 0 }
    eq(away.calls, ["stopped 1 30", "unwatched 2"], "sent once the server is back")
    eq(held.watch.pending.map(\.ratingKey), ["emby-a1:51"], "the other server's still waits")
    eq(held.saved.count, before + 1, "saved once")
    near.clearCalls()
    held.unreachable = []
    await held.watch.mark(WatchedTitle(aMovie("emby-a1:51", tmdb: "6", minutes: 200)), watched: true).value
    eq(held.watch.pending, [], "a mark that gets through lets go of what was held")

    held.watch.reset(pending: [
        PendingReports.Report(serverId: "srv", ratingKey: "1", positionMs: 30, durationMs: 1, watched: nil, atMs: held.now),
        PendingReports.Report(serverId: "old-server", ratingKey: "2", positionMs: 30, durationMs: 1, watched: nil, atMs: held.now),
        PendingReports.Report(serverId: "emby-b2", ratingKey: "emby-b2:7", positionMs: 30, durationMs: 1, watched: nil, atMs: held.now),
    ])
    held.ids = [:]
    await held.watch.sendPending { _ in 0 }
    eq(held.watch.pending.count, 3, "with no server readable now, nothing is let go")
    held.ids = ["plex": "srv", "emby-a1": "emby-a1"]
    away.clearCalls()
    await held.watch.sendPending { _ in 2_000 }
    check(held.watch.pending.isEmpty && away.calls.isEmpty, "seen since, or for a server no longer set up: dropped unsent")
    await held.watch.sendPending { _ in 0 }
    held.ids = [:]
    held.unreachable = ["plex", "emby-a1"]
    await held.watch.report(film, state: "stopped", positionMs: 30, durationMs: 100 * minute).value
    eq(held.watch.pending, [], "a server signed out of meanwhile holds nothing")

    // MARK: A whole season, on every server that has it

    // One server: the copies sent are exactly those the playlist listed and that server holds differently.
    let solo = FakeServer(shows: [aShow("9", tmdb: "77")])
    let alone = await WatchRig([solo])
    let soloCopies = SeasonMarking.toSend([SeasonCopy(key: "91", durationMs: 40 * minute, positionMs: 0, watched: false),
                                           SeasonCopy(key: "92", durationMs: 40 * minute, positionMs: 0, watched: true),
                                           SeasonCopy(key: "93", durationMs: 40 * minute, positionMs: 5, watched: false)], watched: true)
    await alone.watch.markSeason(soloCopies, watched: true).value
    eq(solo.calls, ["watched 91", "watched 93"], "one server: one call an episode it does not have so, in order, nothing read first")
    eq(alone.watch.pending, [], "one server: nothing held")
    solo.clearCalls()
    await alone.watch.markSeason([], watched: true).value
    eq(solo.calls, [], "nothing to send asks nothing")

    // Two servers, one of which does not answer: the other is not held up, and the first gives up after two.
    let plexA = FakeServer(shows: [aShow("9", tmdb: "77")])
    let embyA = FakeServer(.emby, id: "emby-a1", shows: [aShow("60", tmdb: "77")])
    let pair = await WatchRig([plexA, embyA])
    embyA.setSilent(true)
    let both = [SeasonCopy(key: "91", durationMs: 40 * minute, positionMs: 0, watched: false),
                SeasonCopy(key: "emby-a1:61", durationMs: 41 * minute, positionMs: 0, watched: false),
                SeasonCopy(key: "92", durationMs: 40 * minute, positionMs: 0, watched: false),
                SeasonCopy(key: "emby-a1:62", durationMs: 41 * minute, positionMs: 0, watched: false),
                SeasonCopy(key: "emby-a1:63", durationMs: 41 * minute, positionMs: 0, watched: false)]
    await pair.watch.markSeason(both, watched: true).value
    eq(plexA.calls, ["watched 91", "watched 92"], "two servers: the one that answers gets all of its own")
    eq(embyA.calls, ["watched 61", "watched 62"], "two servers: the one that does not is tried twice, then left")
    eq(pair.watch.pending.map(\.ratingKey), ["emby-a1:61", "emby-a1:62", "emby-a1:63"], "what it did not take is held, all of it")
    check(pair.watch.pending.allSatisfy { $0.serverId == "emby-a1" && $0.watched == true && $0.positionMs == 0 }, "held as watched, for that server")
    embyA.setSilent(false); embyA.clearCalls(); plexA.clearCalls()
    await pair.watch.markSeason([both[3], both[4]], watched: true).value
    eq(embyA.calls, ["watched 62", "watched 63"], "sent once it answers")
    eq(plexA.calls, [], "and the other server is not asked again")
    eq(pair.watch.pending.map(\.ratingKey), ["emby-a1:61"], "and let go of what got through")

    // Three servers: each told of its own copies, under its own keys, none waiting on another.
    let plexB = FakeServer(shows: [aShow("9", tmdb: "77")])
    let embyB = FakeServer(.emby, id: "emby-a1", shows: [aShow("60", tmdb: "77")])
    let jellyB = FakeServer(.jellyfin, id: "jellyfin-b2", shows: [aShow("80", tmdb: "77")])
    let three = await WatchRig([plexB, embyB, jellyB])
    let all3 = [SeasonCopy(key: "91", durationMs: 1, positionMs: 3, watched: true),
                SeasonCopy(key: "emby-a1:61", durationMs: 1, positionMs: 0, watched: true),
                SeasonCopy(key: "jellyfin-b2:81", durationMs: 1, positionMs: 0, watched: true),
                SeasonCopy(key: "jellyfin-b2:82", durationMs: 1, positionMs: 0, watched: false)]
    await three.watch.markSeason(SeasonMarking.toSend(all3, watched: false), watched: false).value
    eq(plexB.calls, ["unwatched 91"], "three servers: Plex")
    eq(embyB.calls, ["unwatched 61"], "three servers: Emby")
    eq(jellyB.calls, ["unwatched 81"], "three servers: Jellyfin, only what it holds as seen")
    eq(three.watch.pending, [], "three servers: nothing held")

    // A season mark and then one episode's: the last choice is the one that stands.
    plexB.clearCalls()
    let seasonTask = three.watch.markSeason([SeasonCopy(key: "91", durationMs: 1, positionMs: 0, watched: false)], watched: true)
    let episodeTask = three.watch.mark(WatchedTitle(key: "91", durationMs: 1), watched: false)
    await seasonTask.value; await episodeTask.value
    eq(plexB.calls, ["watched 91", "unwatched 91"], "an episode marked after its season goes after it")

    // MARK: A season of a show opened from a server

    let home = FakeServer(shows: [aShow("9", tmdb: "77")], episodes: ["9": (1...4).map { anEpisode("9\($0)", of: "9", 1, $0) }])
    let other = FakeServer(.emby, id: "emby-a1", shows: [aShow("60", tmdb: "77")],
                           episodes: ["60": (1...4).map { anEpisode("6\($0)", of: "60", 1, $0) }])
    let third = FakeServer(.jellyfin, id: "jellyfin-j1", shows: [aShow("70", tmdb: "77")],
                           episodes: ["70": (1...4).map { anEpisode("7\($0)", of: "70", 1, $0) }])
    let season = (1...4).map { WatchedTitle(anEpisode("9\($0)", of: "9", 1, $0)) }
    let whole = await WatchRig([home, other, third])
    await whole.watch.markAll(season, watched: true).value
    eq(home.calls, ["episodes 9", "watched 91", "watched 92", "watched 93", "watched 94"], "the season's own server, read once")
    eq(other.calls, ["episodes 60", "watched 61", "watched 62", "watched 63", "watched 64"], "and the other")
    eq(third.calls, ["episodes 70", "watched 71", "watched 72", "watched 73", "watched 74"], "and a Jellyfin server too")
    eq(whole.saved.count, 0, "nothing is held")
    home.clearCalls(); other.clearCalls(); third.clearCalls()
    await whole.watch.markAll(season, watched: false).value
    check(home.calls == ["episodes 9"] && other.calls == ["episodes 60"] && third.calls == ["episodes 70"], "episodes already as asked are not sent")

    // One that cannot be reached holds up nothing, and is told later.
    whole.unreachable = ["plex"]
    await whole.watch.markAll(season, watched: true).value
    eq(whole.watch.pending.map(\.ratingKey), ["91", "92", "93", "94"], "held for the one away")
    eq(whole.saved.count, 1, "saved once")
    check(other.calls.contains("watched 64"), "the other got it")
    whole.unreachable = []
    home.setSilent(true); home.clearCalls()
    await whole.watch.markAll(season, watched: true).value
    eq(home.calls, ["episodes 9", "watched 91", "watched 92"], "asked no more after failing twice")
    eq(whole.watch.pending.count, 4, "all of it still held")
    home.setSilent(false)
    await whole.watch.markAll(season, watched: true).value
    eq(whole.watch.pending, [], "let go once it gets through")
    home.clearCalls()
    await whole.watch.markAll([WatchedTitle(aMovie("1", tmdb: "5"))], watched: true).value
    eq(home.calls, ["watched 1"], "a title that is no episode goes as it is")
}

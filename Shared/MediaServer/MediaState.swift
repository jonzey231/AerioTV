import Foundation

// Pure decisions for the media server feature (button state, watch state, notes). Ported from the
// Android app (core/media/state/*, feature/mediaserver/DiscoverBadge.kt, NextEpisodeLabel.kt).

/// The time left on a download, only when the request server reported one. Never worked out from
/// how fast the percent moves: that would jump around and promise more than the server said.
enum DownloadEta {
    /// "HH:MM:SS", or "D.HH:MM:SS" when a day or more is left. Anything else reads as unknown.
    static func parseTimeLeft(_ text: String?) -> Int64? {
        guard let t = text?.trimmingCharacters(in: .whitespaces), !t.isEmpty,
              let re = try? NSRegularExpression(pattern: #"^(?:(\d+)\.)?(\d+):(\d+):(\d+)(?:\.\d+)?$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        func g(_ i: Int) -> Int64? {
            let r = m.range(at: i)
            guard r.location != NSNotFound, let rr = Range(r, in: t) else { return nil }
            return Int64(t[rr])
        }
        guard let h = g(2), let min = g(3), let sec = g(4) else { return nil }
        return (g(1) ?? 0) * 86_400 + h * 3_600 + min * 60 + sec
    }

    /// "about 12 min left", or nil when there is no finish time or it has already passed.
    static func left(finishesAt: Date?, now: Date) -> String? {
        guard let finish = finishesAt else { return nil }
        let seconds = Int64(finish.timeIntervalSince(now))
        if seconds <= 0 { return nil }
        if seconds < 60 { return "under 1 min left" }
        if seconds < 3_600 { return "about \((seconds + 59) / 60) min left" }
        if seconds < 86_400 {
            let minutes = (seconds + 59) / 60
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? "about \(h) h left" : "about \(h) h \(m) min left"
        }
        return "over a day left"
    }

    static func label(percent: Int, finishesAt: Date?, now: Date) -> String {
        "Downloading \(percent)%" + (left(finishesAt: finishesAt, now: now).map { ", \($0)" } ?? "")
    }
}

/// What a title page offers.
enum TitleAction: Sendable, Equatable {
    /// Something here can be played. `canRequestMore` for a show with seasons still missing.
    case play(canRequestMore: Bool)
    case request
    case requested
    case downloading(percent: Int, finishesAt: Date?)
    /// The request server has it, but it is not in the library yet.
    case notInLibraryYet
    case unavailable
}

enum TitleActions {
    /// `playable` means the playlist or the media server has it now. `status` is nil when no
    /// request server is connected, and then nothing about requests is ever offered.
    static func of(playable: Bool, status: SeerrStatus?, download: SeerrDownload?) -> TitleAction {
        if playable { return .play(canRequestMore: status == .partiallyAvailable) }
        guard let status, status != .blocklisted else { return .unavailable }
        switch status {
        case .pending: return .requested
        case .processing:
            if let d = download { return .downloading(percent: d.percent, finishesAt: d.finishesAt) }
            return .requested
        // Available on the server but not found here yet: the library has not been read since.
        case .available: return .notInLibraryYet
        default: return .request
        }
    }
}

/// What to tell the media server about one playback, and which position to resume from.
enum WatchRules {
    private static let watched = 0.9
    private static let lengthTolerance = 0.05
    private static let lengthSlackMs: Int64 = 120_000

    static func isWatched(positionMs: Int64, durationMs: Int64) -> Bool {
        durationMs > 0 && Double(positionMs) >= Double(durationMs) * watched
    }

    /// Whether a position in one copy means the same moment in the other. A different cut or a
    /// longer intro would resume in the wrong place. An unknown length counts as different.
    static func sameLength(playingMs: Int64, serverMs: Int64) -> Bool {
        guard playingMs > 0, serverMs > 0 else { return false }
        return abs(playingMs - serverMs) <= max(lengthSlackMs, Int64(Double(serverMs) * lengthTolerance))
    }

    /// The server's position when it is the newer of the two, else nil to keep this device's.
    /// `serverSeenSec` is in seconds, as the server sends it; `localUpdatedMs` in milliseconds.
    static func serverResume(serverOffsetMs: Int64, serverSeenSec: Int64, localUpdatedMs: Int64) -> Int64? {
        serverOffsetMs > 0 && serverSeenSec * 1000 > localUpdatedMs ? serverOffsetMs : nil
    }
}

/// Plex titles the person took out of Continue Watching. The server's own progress is left alone;
/// the app remembers when each was hidden, and the title returns only once it is watched again.
enum ContinueHide {
    private static let maxEntries = 200

    static func movieKey(_ ratingKey: String) -> String { "m:\(ratingKey)" }
    /// A show is one entry however many of its episodes are partly watched.
    static func showKey(_ showRatingKey: String) -> String { "s:\(showRatingKey)" }

    /// `lastViewedAt` is the server's time for the title; `hiddenAt` is that time when it was hidden.
    static func visible(lastViewedAt: Int64, hiddenAt: Int64?) -> Bool {
        guard let hiddenAt else { return true }
        return lastViewedAt > hiddenAt
    }

    /// Insertion order is kept in `order` so the oldest entries drop first.
    static func hide(_ hidden: [String: Int64], order: [String], key: String, lastViewedAt: Int64) -> (hidden: [String: Int64], order: [String]) {
        var h = hidden
        var o = order.filter { $0 != key }
        h[key] = lastViewedAt
        o.append(key)
        while o.count > maxEntries { h[o.removeFirst()] = nil }
        return (h, o)
    }
}

/// Watch state the media server has not taken yet, kept until it can be sent. Only the newest
/// report of each title is kept.
enum PendingReports {
    /// Room for whole seasons marked while a server is away.
    private static let limit = 500
    private static let maxAgeMs: Int64 = 30 * 24 * 60 * 60 * 1000

    /// `watched` nil is a resume position; otherwise the title was marked watched or unwatched.
    struct Report: Sendable, Equatable, Codable {
        let serverId: String
        let ratingKey: String
        let positionMs: Int64
        let durationMs: Int64
        let watched: Bool?
        let atMs: Int64
    }

    static func add(_ list: [Report], _ report: Report) -> [Report] {
        Array((without(list, serverId: report.serverId, ratingKey: report.ratingKey) + [report]).suffix(limit))
    }

    static func without(_ list: [Report], serverId: String, ratingKey: String) -> [Report] {
        list.filter { !($0.serverId == serverId && $0.ratingKey == ratingKey) }
    }

    /// The server saw the title after this was recorded, or it is too old to matter.
    static func isStale(_ report: Report, serverSeenSec: Int64, nowMs: Int64) -> Bool {
        serverSeenSec * 1000 > report.atMs || nowMs - report.atMs > maxAgeMs
    }

    static func encode(_ list: [Report]) -> String {
        guard let data = try? JSONEncoder().encode(list) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    static func decode(_ text: String?) -> [Report] {
        guard let data = text?.data(using: .utf8), let list = try? JSONDecoder().decode([Report].self, from: data) else { return [] }
        return list
    }
}

/// The badge for where a title can be played from, the same wording on every screen. It names the
/// media server ("On Plex", "On Emby"), or "On Media Server" when several are set up.
enum SourceBadge {
    static var plex: String { "On \(ServerNaming.name)" }
    static var partPlex: String { "Partly on \(ServerNaming.name)" }
    static let playlist = "In Playlist"
    static var both: String { "\(ServerNaming.name) + Playlist" }

    /// Whether a note names a media server.
    static func namesServer(_ text: String) -> Bool {
        ServerKind.allCases.contains { text.contains($0.label) } || text.contains(ServerNaming.several)
    }

    /// Nil when it can be played from neither.
    static func of(onPlex: Bool, inPlaylist: Bool) -> String? {
        if onPlex { return inPlaylist ? both : plex }
        return inPlaylist ? playlist : nil
    }

    /// A card among the playlist's. A stand-in (`ServerOnlyMarks`) has no playlist copy, so it names
    /// its server only. With Plex alone it still reads "Plex + Playlist", as it always has.
    static func card(onServer: Bool, standIn: Bool, others: Bool) -> String? {
        standIn && others ? plex : of(onPlex: onServer, inPlaylist: true)
    }
}

/// The words a title page uses for the media server and a request, the same on every page.
/// `server` is the one requests go to. Play buttons name each title's own server instead.
enum DetailCopy {
    static var server: String { ServerNaming.requests }
    static let request = "Request"
    /// The ask when the playlist already plays it: have it on the server too.
    static var getOnServer: String { ServerNaming.isSeveral && !ServerNaming.requestsNamed ? request : "Get on \(server)" }

    /// "42 min left" or "1h 5m left" on a part-watched title; nil when the length is unknown.
    static func timeLeft(positionMs: Int64, durationMs: Int64) -> String? {
        guard durationMs > 0, positionMs > 0, positionMs < durationMs else { return nil }
        let minutes = max(1, (durationMs - positionMs + 59_999) / 60_000)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes) min left"
    }

    /// Where it plays from, or "Not on Plex yet" when neither has it.
    static func sourceBadge(onServer: Bool, inPlaylist: Bool, partly: Bool = false) -> String {
        if partly && !inPlaylist { return SourceBadge.partPlex }
        return SourceBadge.of(onPlex: onServer, inPlaylist: inPlaylist) ?? "Not on \(ServerNaming.name) yet"
    }

    /// A play button's label with the time left on a resume.
    static func withTimeLeft(_ label: String, positionMs: Int64, durationMs: Int64) -> String {
        guard let left = timeLeft(positionMs: positionMs, durationMs: durationMs) else { return label }
        return "\(label) · \(left)"
    }

    /// Under the big Request button, when nothing here plays the title yet.
    static var requestHint: String { "Your \(server) server will get it. It shows up here, ready to play, when it arrives." }

    /// How far through, 0 to 1, or nil when there is nothing to draw.
    static func progress(positionMs: Int64, durationMs: Int64) -> Double? {
        guard durationMs > 0, positionMs > 0 else { return nil }
        return min(1, max(0, Double(positionMs) / Double(durationMs)))
    }

    /// The badge for a request under way, or nil.
    static func statusBadge(_ action: TitleAction) -> String? {
        switch action {
        case .requested: return "Requested"
        case .downloading(let percent, _): return "Downloading \(percent)%"
        default: return nil
        }
    }

    /// The card that takes the Request button's place once it is asked for, or nil.
    static func statusCard(_ action: TitleAction, now: Date) -> DetailStatus? {
        switch action {
        case .requested:
            return DetailStatus(title: "Requested for \(server)", percent: nil, detail: "Waiting to be picked up")
        case .downloading(let percent, let finishesAt):
            let left = DownloadEta.left(finishesAt: finishesAt, now: now).map { $0.prefix(1).uppercased() + $0.dropFirst() }
            return DetailStatus(title: "Downloading to \(server)", percent: percent, detail: left)
        case .notInLibraryYet:
            return DetailStatus(title: "Ready on \(server)", percent: nil, detail: "It shows up here once \(server) has read it in")
        default:
            return nil
        }
    }

    /// What the request page says when there is nothing to press.
    static func statusLabel(_ action: TitleAction, now: Date) -> String? {
        switch action {
        case .play: return nil
        case .request: return "Nothing Left to Request"
        case .requested: return "Requested"
        case .downloading(let percent, let finishesAt): return DownloadEta.label(percent: percent, finishesAt: finishesAt, now: now)
        case .notInLibraryYet: return "Not in \(server) Yet"
        case .unavailable: return "Not Available"
        }
    }
}

/// A request on its way, drawn where its Request button was.
struct DetailStatus: Sendable, Equatable {
    let title: String
    let percent: Int?
    let detail: String?
}

/// Where a title page's secondary actions sit on each kind of screen.
enum DetailLayout {
    /// Round buttons a phone row holds, More included.
    static let phoneSlots = 4

    /// The phone's round buttons, then what its More sheet holds. More takes a slot only when needed.
    static func phone<T>(_ actions: [T]) -> (round: [T], more: [T]) {
        if actions.count <= phoneSlots { return (actions, []) }
        return (Array(actions.prefix(phoneSlots - 1)), Array(actions.dropFirst(phoneSlots - 1)))
    }

    /// The TV row beside the play buttons, then the More menu.
    static func tv<T>(_ actions: [T], inRow: (T) -> Bool) -> (row: [T], more: [T]) {
        (actions.filter(inRow), actions.filter { !inRow($0) })
    }
}

/// The note on a Discover poster: whether the title is already on the server or already asked for.
/// A title that can simply be requested has no note, so the notes that are there stand out.
enum DiscoverBadge {
    static func of(status: SeerrStatus, download: SeerrDownload?) -> String? {
        switch status {
        case .available: return SourceBadge.plex
        case .partiallyAvailable: return SourceBadge.partPlex
        case .pending: return "Requested"
        case .processing: return download != nil ? "Downloading" : "Requested"
        default: return nil
        }
    }
}

/// The line that says when a show's next episode comes out. Nothing when the date is unknown or past.
enum NextEpisodeLabel {
    /// `formatDate` renders a date for "on <date>"; it is a parameter so tests need no locale.
    static func of(_ next: SeerrNextEpisode?, today: DayStamp, formatDate: (DayStamp) -> String) -> String? {
        guard let next, !(next.airDate < today) else { return nil }
        let which = "S\(next.season) E\(next.episode)"
        let days = today.days(to: next.airDate)
        let when: String
        switch days {
        case 0: when = "today"
        case 1: when = "tomorrow"
        default: when = "on " + formatDate(next.airDate)
        }
        return "Next episode (\(which)) \(when)"
    }
}

/// A title's watched or part-way mark as a page draws it.
struct WatchMark: Sendable, Equatable {
    var positionMs: Int64
    var durationMs: Int64
    var isFinished: Bool
    /// When it was last played, in milliseconds.
    var updatedMs: Int64
}

/// One server's copy of a playlist episode, and what that server last said about it.
struct SeasonCopy: Sendable, Equatable {
    let key: String
    let durationMs: Int64
    let positionMs: Int64
    let watched: Bool
}

/// Marking a whole season of a playlist show, from the marks its page draws.
enum SeasonMarking {
    /// The copies a server holds differently from what was asked: only these are sent.
    static func toSend(_ copies: [SeasonCopy], watched: Bool) -> [SeasonCopy] {
        copies.filter { $0.positionMs > 0 || $0.watched != watched }
    }

    /// Once a server has failed this many times running, the rest of its copies are held, not tried.
    static let failuresBeforeHolding = 2

    /// Every episode watched through: the season offers to be unwatched instead.
    static func allWatched(_ episodeIDs: [String], marks: [String: WatchMark]) -> Bool {
        !episodeIDs.isEmpty && episodeIDs.allSatisfy { marks[$0]?.isFinished == true }
    }

    static func label(season: Int, allWatched: Bool) -> String {
        "Mark Season \(season) as \(allWatched ? "Unwatched" : "Watched")"
    }
}

/// Draws a playlist title's marks from the media server as well as from this device, so something
/// watched in Plex shows as watched here. Nothing is written: the result is only what the page
/// shows. This device's mark stands when it is the newer of the two.
enum ServerMarks {
    /// What the server says about one playlist title's copy. `seenSec` is in seconds, as the server sends it.
    struct Server: Sendable, Equatable {
        let positionMs: Int64
        let durationMs: Int64
        let viewCount: Int
        let seenSec: Int64

        /// Watched through, not part way through a second viewing.
        var watched: Bool { viewCount > 0 && positionMs == 0 }
        var partWay: Bool { positionMs > 0 }
    }

    static func merge(local: WatchMark?, server: Server?) -> WatchMark? {
        guard let server, server.watched || server.partWay else { return local }
        let seenMs = server.seenSec * 1000
        // A server mark with no time on it still counts when this device has nothing at all.
        if let local, seenMs <= local.updatedMs { return local }
        var base = local ?? WatchMark(positionMs: 0, durationMs: server.durationMs, isFinished: false, updatedMs: 0)
        if server.watched {
            if server.durationMs > 0 {
                base.positionMs = server.durationMs
                base.durationMs = server.durationMs
            }
            base.updatedMs = seenMs
            base.isFinished = true
            return base
        }
        // A position only means the same moment in a copy of the same length.
        if let local, local.durationMs > 0, !WatchRules.sameLength(playingMs: local.durationMs, serverMs: server.durationMs) {
            return local
        }
        base.positionMs = server.positionMs
        if server.durationMs > 0 { base.durationMs = server.durationMs }
        base.updatedMs = seenMs
        base.isFinished = false
        return base
    }
}

/// Watchlist and hidden-title marks on a title only the media server has (Android
/// ServerKeys.isServerMark). A stand-in for such a title carries `standInServerID` and an id
/// starting "plexlib:" (a library tile) or "plex:" (a Continue Watching page). These marks never go
/// into iCloud, cloud snapshot or Dispatcharr Sync rows: an app without the media server feature
/// reads those rows and would show a blank tile. And a list applied from another device never
/// removes them from this one. Every sync writer and every remote apply of the watchlist or hidden
/// titles goes through here (Scripts/media-server-tests/server_marks_guard.py holds them to it).
enum ServerOnlyMarks {
    /// The serverID of every stand-in for a server-only title (`MoviesHeroPage.plexStandIn`).
    static let standInServerID = "00000000-0000-0000-0000-00000000F1E7"
    private static let idPrefixes = ["plexlib:", "plex:", "ms:"]

    static func isServerMark(vodID: String, serverID: String?) -> Bool {
        if let serverID, serverID.uppercased() == standInServerID { return true }
        return idPrefixes.contains { vodID.hasPrefix($0) }
    }

    /// A watchlist tombstone key, "serverID|vodID" (WatchlistManager.syncKey).
    static func isServerWatchKey(_ key: String) -> Bool {
        let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return false }
        return isServerMark(vodID: parts[1], serverID: parts[0])
    }

    /// A hidden-title key, "movie|<id>" or "series|<id>" (HiddenVODStore.entryKey), in a playlist's bucket.
    static func isServerHiddenKey(_ key: String, serverID: String?) -> Bool {
        let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return isServerMark(vodID: parts.count == 2 ? parts[1] : key, serverID: serverID)
    }

    /// The marks a sync writer may share: server-only ones left out.
    static func shareable<T>(_ marks: [T], vodID: (T) -> String, serverID: (T) -> String?) -> [T] {
        marks.filter { !isServerMark(vodID: vodID($0), serverID: serverID($0)) }
    }

    /// Hidden titles by playlist (serverID -> entry key -> entry), server-only ones left out.
    static func shareableHidden<E>(_ table: [String: [String: E]]) -> [String: [String: E]] {
        partition(table).shared
    }

    /// A remote hidden-title table taken as the whole table: the remote's shareable entries plus this
    /// device's server-only ones, which no remote ever carries.
    static func replacingHidden<E>(local: [String: [String: E]], remote: [String: [String: E]]) -> [String: [String: E]] {
        var out = shareableHidden(remote)
        for (server, kept) in partition(local).device {
            out[server, default: [:]].merge(kept) { _, mine in mine }
        }
        return out
    }

    private static func partition<E>(_ table: [String: [String: E]]) -> (shared: [String: [String: E]], device: [String: [String: E]]) {
        var shared: [String: [String: E]] = [:]
        var device: [String: [String: E]] = [:]
        for (server, map) in table {
            for (key, entry) in map {
                if isServerHiddenKey(key, serverID: server) {
                    device[server, default: [:]][key] = entry
                } else {
                    shared[server, default: [:]][key] = entry
                }
            }
        }
        return (shared, device)
    }
}

/// The episode a show's strip is entered at.
enum StripEntry {
    /// The one after the last watched of `ids` (in episode order), or that one while it is
    /// unfinished, whatever is unwatched before it. Episodes marked together share one time, and the
    /// furthest of them counts. The last episode stands when nothing follows it.
    static func id(in ids: [String], marks: [String: WatchMark]) -> String? {
        let seen = ids.indices.filter { marks[ids[$0]] != nil }
        let newest = seen.max { (marks[ids[$0]]!.updatedMs, $0) < (marks[ids[$1]]!.updatedMs, $1) }
        guard let newest else { return nil }
        return marks[ids[newest]]!.isFinished ? ids[min(newest + 1, ids.count - 1)] : ids[newest]
    }
}

import Foundation

/// Where one of this person's requests stands.
enum RequestState: String, Sendable, Codable {
    case awaitingApproval, searching, downloading, notOnServerYet, ready, declined, failed
}

/// A requested title as its card shows it. `readyAtMs` is 0 until it has arrived.
struct RequestedTitle: Sendable, Equatable, Codable {
    let tmdbId: Int
    let isMovie: Bool
    let title: String
    var year: Int? = nil
    var posterPath: String? = nil
    var readyAtMs: Int64 = 0

    var key: String { requestKey(tmdbId: tmdbId, isMovie: isMovie) }
}

struct OpenRequest: Sendable, Equatable {
    let title: RequestedTitle
    let state: RequestState
    var percent: Int? = nil
    var finishesAt: Date? = nil
}

/// What this device remembers between checks: what is still waited for and what has arrived.
struct ReadyBoard: Sendable, Equatable, Codable {
    var waiting: Set<String> = []
    var ready: [RequestedTitle] = []
    /// Oldest first, so the oldest drop first.
    var dismissed: [String] = []
    /// How many checks found each title still "not on server yet" (RequestPolling). Optional so a
    /// board saved before it existed still reads.
    var notOnServerChecks: [String: Int]? = nil
}

/// Decides what a request is doing and which titles have just arrived.
enum RequestRules {
    // The request server's own numbers for a request.
    private static let pending = 1, declinedStatus = 3, failedStatus = 4, completed = 5
    private static let maxReady = 20, maxDismissed = 200

    /// Ready needs both: the request server says it is there, and the media server shows it.
    static func state(requestStatus: Int, media: SeerrStatus, downloading: Bool, onServer: Bool, seasonsDone: Bool = false) -> RequestState {
        let arrived = media == .available || requestStatus == completed || seasonsDone
        if requestStatus == declinedStatus { return .declined }
        if requestStatus == failedStatus { return .failed }
        if arrived && onServer { return .ready }
        if arrived { return .notOnServerYet }
        if downloading { return .downloading }
        if requestStatus == pending { return .awaitingApproval }
        return .searching
    }

    static func isWaiting(_ s: RequestState) -> Bool { s != .ready && s != .declined && s != .failed }

    struct Update: Equatable { let board: ReadyBoard; let newlyReady: [RequestedTitle] }

    /// Folds the latest `requests` into `board`. Only a title this device saw waiting is announced,
    /// so signing in does not announce everything that ever arrived. An arrived title stays until it
    /// is dismissed or played; `playedAtMs` is when the media server last saw each one watched.
    /// `unread`: requests whose name could not be read this time. One that was waited for still is,
    /// or its arrival would never be announced.
    static func update(board: ReadyBoard, requests: [OpenRequest], playedAtMs: [String: Int64], nowMs: Int64,
                       unread: Set<String> = []) -> Update {
        // One title can have several requests (seasons); it has arrived when none is still waiting.
        var byKey: [String: [OpenRequest]] = [:]
        var order: [String] = []
        for r in requests {
            if byKey[r.title.key] == nil { order.append(r.title.key) }
            byKey[r.title.key, default: []].append(r)
        }
        let waiting = Set(order.filter { k in byKey[k]!.contains { isWaiting($0.state) } }).union(board.waiting.intersection(unread))
        let arrivedKeys = order.filter { k in !waiting.contains(k) && byKey[k]!.contains { $0.state == .ready } }
        let dismissed = board.dismissed.filter { !waiting.contains($0) }
        let dismissedSet = Set(dismissed)
        let newly: [RequestedTitle] = arrivedKeys
            .filter { board.waiting.contains($0) && !dismissedSet.contains($0) }
            .map { var t = byKey[$0]![0].title; t.readyAtMs = nowMs; return t }
        let newKeys = Set(newly.map(\.key))
        let kept = board.ready.filter { !newKeys.contains($0.key) && !waiting.contains($0.key) && !dismissedSet.contains($0.key) }
        let all = newly + kept
        let played = all.filter { (playedAtMs[$0.key] ?? 0) > $0.readyAtMs }
        let unplayed = all.filter { (playedAtMs[$0.key] ?? 0) <= $0.readyAtMs }
        let gone = Array((dismissed + played.map(\.key)).suffix(maxDismissed))
        let unplayedKeys = Set(unplayed.map(\.key))
        return Update(board: ReadyBoard(waiting: waiting, ready: Array(unplayed.prefix(maxReady)), dismissed: gone),
                      newlyReady: newly.filter { unplayedKeys.contains($0.key) })
    }

    /// What "My Requests" shows: everything that has not arrived, except a declined or failed request
    /// the person has cleared.
    static func visibleOpen(_ requests: [OpenRequest], dismissed: Set<String>) -> [OpenRequest] {
        var seen = Set<String>()
        return requests.filter { $0.state != .ready }
            .filter { !(isClearable($0.state) && dismissed.contains($0.title.key)) }
            .filter { seen.insert($0.title.key).inserted }
    }

    /// What the request rows show: the requests still open, then the arrived titles not yet played
    /// or dismissed, which "Ready to Watch" lists.
    static func shown(_ requests: [OpenRequest], board: ReadyBoard) -> [OpenRequest] {
        let dismissed = Set(board.dismissed)
        return visibleOpen(requests, dismissed: dismissed)
            + board.ready.filter { !dismissed.contains($0.key) }.map { OpenRequest(title: $0, state: .ready) }
    }

    /// A request that ended without arriving, which the person can clear.
    static func isClearable(_ s: RequestState) -> Bool { s == .declined || s == .failed }

    static func dismiss(_ board: ReadyBoard, key: String) -> ReadyBoard {
        var b = board
        b.ready = board.ready.filter { $0.key != key }
        b.dismissed = Array((board.dismissed.filter { $0 != key } + [key]).suffix(maxDismissed))
        return b
    }
}

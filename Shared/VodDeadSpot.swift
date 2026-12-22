import Foundation

/// What to do when a movie or episode freezes on a part of the file the
/// server will not send, while the rest of the file loads (Android TV log
/// 2026-12-21: an episode froze twice at the same second, and every reopen at
/// that byte was handed the same dead provider link).
///
/// Restarting at the same position through the same server session meets the
/// same silence. So the first restart asks for a new session, and the ones
/// after it move further ahead. If none of them loads, the viewer goes back to
/// where the picture froze and the normal retry and error card take over.
struct VodDeadSpot {
    enum Step: Equatable {
        /// Restart here with a new server session.
        case freshSession(atMs: Int32)
        /// Restart further on; part of the title is lost.
        case skip(toMs: Int32)
        /// Nothing loaded: restore this position and stop recovering.
        case goBack(toMs: Int32)
    }

    /// Two minutes in all.
    static let stepsMs: [Int32] = [10_000, 20_000, 30_000, 60_000]
    /// Never skip into the last minute: that would count the title as watched.
    static let endGuardMs: Int32 = 60_000
    /// A failure this long after the last one is a new spot.
    static let staleSeconds: TimeInterval = 120
    /// A restart can report position 0 until its resume seek lands.
    private static let startNoiseMs: Int32 = 2_000

    private var originMs: Int32 = 0
    private var targetMs: Int32 = 0
    private var skips = 0
    private var failedAt: Date?
    private var gaveUp = false

    /// True from the first restart until playback moves on or it gives up.
    var isRecovering: Bool { failedAt != nil && !gaveUp }
    var hasSkipped: Bool { isRecovering && skips > 0 }

    /// The next step for a freeze at `positionMs`, or nil to leave it alone.
    mutating func next(positionMs: Int32, durationMs: Int32, now: Date = Date()) -> Step? {
        if let last = failedAt, isNewSpot(positionMs, since: last, now: now) { self = VodDeadSpot() }
        guard failedAt != nil else {
            guard positionMs > Self.startNoiseMs else { return nil }
            failedAt = now
            originMs = positionMs
            targetMs = positionMs
            return .freshSession(atMs: positionMs)
        }
        failedAt = now
        guard !gaveUp else { return nil }
        // An unknown length reports 0.
        guard skips < Self.stepsMs.count, durationMs > 0,
              targetMs + Self.stepsMs[skips] <= durationMs - Self.endGuardMs else {
            gaveUp = true
            return .goBack(toMs: originMs)
        }
        targetMs += Self.stepsMs[skips]
        skips += 1
        return .skip(toMs: targetMs)
    }

    private func isNewSpot(_ positionMs: Int32, since last: Date, now: Date) -> Bool {
        if now.timeIntervalSince(last) > Self.staleSeconds { return true }
        if positionMs > targetMs + 3_000 { return true }
        return positionMs > Self.startNoiseMs && positionMs < originMs - 10_000
    }

    /// The same title through a new Dispatcharr session, which fetches a new
    /// provider link. Dropping the session id would not do: the server then
    /// hands back the idle session it already has for this viewer. Nil when
    /// the address is not a Dispatcharr movie or episode.
    static func freshSessionURL(_ url: URL, now: Date = Date(),
                                random: Int = Int.random(in: 1000...9999)) -> URL? {
        let comps = url.pathComponents
        guard let p = comps.firstIndex(of: "proxy"), p + 3 < comps.count,
              comps[p + 1] == "vod", ["movie", "episode"].contains(comps[p + 2]),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let session = "vod_\(Int(now.timeIntervalSince1970 * 1000))_\(random)"
        c.path = "/" + (Array(comps[1...(p + 3)]) + [session]).joined(separator: "/")
        return c.url
    }
}

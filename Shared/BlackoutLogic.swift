import Foundation

// MARK: - Blackout check, the pure rules
//
// A channel can carry several feeds, and one of them may show a "not
// available in your region" slate while another has the game. The server
// cannot tell: a slate is a healthy stream. These rules decide which picture
// is a blackout and walk the other feeds. Foundation only, so
// Scripts/blackout-tests compiles this file as it ships. Parity with the
// Android app's core/playback/blackout.

/// A small grayscale picture, one byte of brightness per pixel.
struct LumaFrame: Sendable {
    let width: Int
    let height: Int
    let luma: [UInt8]

    /// Average brightness, 0 (black) to 255 (white).
    var mean: Double {
        guard !luma.isEmpty else { return 0 }
        return Double(luma.reduce(0) { $0 + Int($1) }) / Double(luma.count)
    }

    /// How much the picture varies from its own average (0 = one flat color).
    var spread: Double {
        guard !luma.isEmpty else { return 0 }
        let m = mean
        let acc = luma.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) }
        return (acc / Double(luma.count)).squareRoot()
    }
}

enum BlackoutReason: Equatable, Sendable {
    case noticeText, sameAsBlackout, blank
}

enum FrameVerdict: Equatable, Sendable {
    case blackout(BlackoutReason)
    /// The picture is moving: real programming.
    case live
    /// Still, but nothing says it is a blackout. Treated as playable.
    case stillUnknown
    case unreadable
}

enum BlackoutJudge {
    /// Measured on a real slate (0.34 to 0.55) against a live game (7.5+).
    static let stillMaxDiff = 1.5
    static let sameSlateMaxDiff = 12.0
    static let blankMaxMean = 12.0
    static let blankMaxSpread = 6.0

    static func meanAbsDiff(_ a: LumaFrame, _ b: LumaFrame) -> Double {
        guard a.width == b.width, a.height == b.height, a.luma.count == b.luma.count, !a.luma.isEmpty else {
            return .greatestFiniteMagnitude
        }
        var sum = 0
        for i in 0..<a.luma.count { sum += abs(Int(a.luma[i]) - Int(b.luma[i])) }
        return Double(sum) / Double(a.luma.count)
    }

    static func isStill(_ frames: [LumaFrame]) -> Bool {
        guard frames.count >= 2 else { return false }
        for i in 1..<frames.count where meanAbsDiff(frames[i - 1], frames[i]) > stillMaxDiff {
            return false
        }
        return true
    }

    /// `noticeText` is only ever consulted for a still picture: a running game
    /// or movie whose graphics say "unavailable" is never a blackout.
    static func judge(_ frames: [LumaFrame], noticeText: String?, reference: LumaFrame?) -> FrameVerdict {
        guard frames.count >= 2 else { return .unreadable }
        guard isStill(frames) else { return .live }
        let first = frames[0]
        if BlackoutText.looksLikeBlackout(noticeText) { return .blackout(.noticeText) }
        if let reference, meanAbsDiff(first, reference) <= sameSlateMaxDiff {
            return .blackout(.sameAsBlackout)
        }
        if first.mean <= blankMaxMean && first.spread <= blankMaxSpread { return .blackout(.blank) }
        return .stillUnknown
    }
}

enum BlackoutText {
    private static let phrases = [
        "blackout", "black out", "blacked out", "unavailable", "not available",
        "isn't available", "isnt available", "no longer available", "in your region",
        "in your area", "not authorized", "not authorised", "geo restricted",
        "geo-restricted", "blocked in your", "rights restrictions", "not licensed",
    ]

    static func looksLikeBlackout(_ text: String?) -> Bool {
        guard let text else { return false }
        let flat = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return phrases.contains { flat.contains($0) }
    }
}

/// Which feeds were found blacked out, per channel. In memory only; a
/// blackout ends with the game, so every mark expires.
struct BlackoutFeedTracker {
    static let defaultTTL: TimeInterval = 3 * 60 * 60

    var clock: () -> Date = { Date() }
    var ttl: TimeInterval = defaultTTL
    private var marks: [String: [Int: Date]] = [:]

    mutating func markBlackedOut(_ channelID: String, _ feedID: Int) {
        marks[channelID, default: [:]][feedID] = clock()
    }

    mutating func markGood(_ channelID: String, _ feedID: Int) {
        marks[channelID]?[feedID] = nil
    }

    func isBlackedOut(_ channelID: String, _ feedID: Int) -> Bool {
        guard let at = marks[channelID]?[feedID] else { return false }
        return clock().timeIntervalSince(at) <= ttl
    }

    mutating func reset(_ channelID: String) {
        marks[channelID] = nil
    }
}

/// One playable feed of a channel (a Dispatcharr stream).
struct BlackoutFeed: Equatable, Sendable {
    let id: Int
    let name: String
    /// stream_hash: /proxy/ts/stream/<hash> plays this feed alone.
    let hash: String
}

/// A few frames of one feed, and a way to read the words off its picture.
struct FrameSample {
    let frames: [LumaFrame]
    /// Slow, so only called when the frames are still.
    let readText: @MainActor () async -> String?
}

enum BlackoutWalkResult: Equatable {
    case found(BlackoutFeed, skipped: [BlackoutFeed])
    case allBlackedOut(skipped: [BlackoutFeed])
    case notCheckable
}

@MainActor
protocol BlackoutWalkPorts {
    /// Frames of whatever is playing now, or nil when the picture can't be read.
    func sample() async -> FrameSample?
    /// Switch to `feed` and wait for its picture; false when it will not start.
    func play(_ feed: BlackoutFeed) async -> Bool
    func progress(position: Int, total: Int, feed: BlackoutFeed)
}

/// Walks a channel's other feeds until one shows real picture.
@MainActor
enum BlackoutWalker {
    static func walk(channelID: String,
                     feeds: [BlackoutFeed],
                     currentFeedID: Int?,
                     reference: LumaFrame?,
                     tracker: inout BlackoutFeedTracker,
                     ports: BlackoutWalkPorts) async -> BlackoutWalkResult {
        guard feeds.count >= 2 else { return .notCheckable }
        let start = feeds.firstIndex { $0.id == currentFeedID } ?? 0
        tracker.markBlackedOut(channelID, feeds[start].id)

        // Start after the playing feed and wrap.
        let order = (1..<feeds.count).map { feeds[(start + $0) % feeds.count] }
        var candidates = order.filter { !tracker.isBlackedOut(channelID, $0.id) }
        if candidates.isEmpty {
            // Everything was marked earlier: a press always looks again.
            tracker.reset(channelID)
            tracker.markBlackedOut(channelID, feeds[start].id)
            candidates = order
        }

        var skipped = [feeds[start]]
        for (i, feed) in candidates.enumerated() {
            if Task.isCancelled { return .notCheckable }
            ports.progress(position: i + 1, total: candidates.count, feed: feed)
            let started = await ports.play(feed)
            if Task.isCancelled { return .notCheckable }
            guard started else {
                tracker.markBlackedOut(channelID, feed.id)
                skipped.append(feed)
                continue
            }
            guard let sample = await ports.sample() else { return .notCheckable }
            let text = BlackoutJudge.isStill(sample.frames) ? await sample.readText() : nil
            switch BlackoutJudge.judge(sample.frames, noticeText: text, reference: reference) {
            case .blackout:
                tracker.markBlackedOut(channelID, feed.id)
                skipped.append(feed)
            case .unreadable:
                return .notCheckable
            case .live, .stillUnknown:
                tracker.markGood(channelID, feed.id)
                return .found(feed, skipped: skipped)
            }
        }
        return .allBlackedOut(skipped: skipped)
    }
}

/// The direct-play URL for one feed, built from the channel's own proxy URL.
enum BlackoutFeedURL {
    private static let marker = "/proxy/ts/stream/"

    /// Replaces the channel uuid with `hash`, keeping server and query. A
    /// native-HLS request is put back on MPEG-TS: one feed by hash goes
    /// through the TS remuxer. nil when this is not a Dispatcharr proxy URL.
    static func forHash(_ channelURL: String, _ hash: String) -> String? {
        guard !hash.isEmpty, let range = channelURL.range(of: marker) else { return nil }
        let rest = channelURL[range.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        guard end > rest.startIndex else { return nil }
        let url = String(channelURL[..<range.upperBound]) + hash + String(rest[end...])
        return url.replacingOccurrences(of: "output_format=hls", with: "output_format=mpegts")
    }
}

/// Which feed the player is pinned to. While pinned it plays one feed
/// directly, so the failover walk must not change_stream the shared channel
/// and channel retention must not keep a feed's session alive. Locked: the
/// player reads it off more than one isolation.
final class BlackoutPin: @unchecked Sendable {
    static let shared = BlackoutPin()

    struct Pinned {
        let channelID: String
        let feedID: Int
        /// The channel's own URL, to go back to.
        let original: URL
        let url: URL
    }

    private let lock = NSLock()
    private var pinned: Pinned?
    private var feedURLs: Set<String> = []

    var current: Pinned? { lock.withLock { pinned } }

    func pin(channelID: String, feedID: Int, original: URL, url: URL) {
        lock.withLock {
            pinned = Pinned(channelID: channelID, feedID: feedID, original: original, url: url)
            feedURLs.insert(url.absoluteString)
        }
    }

    func clear() { lock.withLock { pinned = nil } }

    func isPinned(_ channelID: String) -> Bool {
        lock.withLock { pinned?.channelID == channelID }
    }

    /// True when either end of a source change is a single-feed URL.
    func involvesFeed(_ old: URL, _ new: URL) -> Bool {
        lock.withLock { feedURLs.contains(old.absoluteString) || feedURLs.contains(new.absoluteString) }
    }
}

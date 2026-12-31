import Foundation

// MARK: - Stream Format Classification
/// Classifies a stream URL as HLS, MPEG-TS, or unknown to decide which player engine to use.
enum StreamFormat {
    case hls
    case mpegTS
    case unknown
}

/// Inspects a URL's path/extension to determine the likely stream format.
/// Conservative: only classifies as HLS when the extension is literally `.m3u8`
/// or the URL explicitly requests Dispatcharr's HLS output. Path-based
/// heuristics (e.g. "/proxy/hls/") are unreliable because many servers
/// return raw MPEG-TS from those endpoints despite the name.
func classifyStreamURL(_ url: URL) -> StreamFormat {
    let ext  = url.pathExtension.lowercased()
    // HLS, only trust the file extension, not the path
    if ext == "m3u8" {
        return .hls
    }
    // TEST (branch test/avplayer-hls-engine): Dispatcharr's native HLS
    // output is requested via an explicit query parameter; only the app
    // itself appends it (after a capability probe), so it is as
    // trustworthy as the extension.
    if let query = url.query,
       query.contains("output_format=hls") || query.contains("output=hls") {
        return .hls
    }
    // MPEG-TS
    if ext == "ts" || url.path.lowercased().contains("/proxy/ts/") {
        return .mpegTS
    }
    return .unknown
}

/// TEST (branch test/avplayer-hls-engine): the same URL rewritten to
/// request Dispatcharr's native server-side HLS output. REPLACES any
/// existing output_format/output value: the app bakes
/// `?output_format=mpegts` into Dispatcharr stream URLs for the mpv
/// path, and an earlier defer-to-existing guard here made the probe
/// ask for TS, caching "no native HLS" against capable servers.
/// Inverse of `appendingHLSOutputFormat`: the raw TS URL again.
func removingHLSOutputFormat(_ url: URL) -> URL {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    let items = (components.queryItems ?? []).filter { $0.name != "output_format" }
    components.queryItems = items.isEmpty ? nil : items
    return components.url ?? url
}

func appendingHLSOutputFormat(_ url: URL) -> URL {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return url
    }
    var items = (components.queryItems ?? []).filter {
        $0.name != "output_format" && $0.name != "output"
    }
    items.append(URLQueryItem(name: "output_format", value: "hls"))
    components.queryItems = items
    return components.url ?? url
}

/// Dispatcharr native HLS session (PR 1344, hls-test): the entry GET
/// `/proxy/ts/stream/<uuid>?output_format=hls` answers 302 to an opaque
/// `/proxy/hls/<token>/index.m3u8` plus the header
/// `X-Dispatcharr-Session-Token`. Every GET of the ENTRY URL mints a new
/// client, and AVPlayer refetches the entry URL several times while it opens
/// an asset, so the app resolves the redirect ONCE and hands AVPlayer the
/// token playlist. `DELETE /api/proxy/hls/sessions/<token>/` stops the
/// client at once instead of waiting ~55 s for the ghost reaper.
enum HLSSessionResolver {
    static let tokenHeader = "X-Dispatcharr-Session-Token"

    struct Resolved {
        let playlistURL: URL
        let token: String?
        let status: Int
        /// The entry URL the sign-in was sent to: the token playlist and the
        /// session DELETE get it only when RedirectAuthPolicy keeps it from here.
        let entry: URL
    }

    /// The tile's headers may carry only the auth pair; without a User-Agent
    /// URLSession sends the CFNetwork default, so the server would list this
    /// client under a different identity than the player's requests.
    static func withUserAgent(_ headers: [String: String]) -> [String: String] {
        if headers.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) { return headers }
        var out = headers
        out["User-Agent"] = DeviceInfo.defaultUserAgent
        return out
    }

    /// Outcome of the entry GET. `notHLS` means the entry proved it is not
    /// an HLS session (Redirect stream profile: 302 straight to the raw
    /// provider .ts, or a 200 body that does not start with #EXTM3U), so the
    /// tile must take the TS remuxer path. `unknown` keeps the old behavior
    /// (open the entry URL directly).
    enum Outcome {
        case hls(Resolved)
        case notHLS(String)
        case unknown
    }

    static func resolve(entry: URL, headers: [String: String]) async -> Outcome {
        // A held playlist's address: no request of any kind.
        if DispatcharrRequestGate.shared.isHeldServer(entry) { return .unknown }
        return await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            let box = ResolveBox(cont)
            var request = URLRequest(url: entry)
            request.timeoutInterval = 15
            for (k, v) in withUserAgent(headers) { request.setValue(v, forHTTPHeaderField: k) }
            let delegate = ResolveDelegate(entry: entry) { result in box.finish(result) }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: request).resume()
            session.finishTasksAndInvalidate()
        }
    }

    /// Best effort: stops the server-side client for `token`. Logs only.
    /// The DELETE goes to the token playlist's host, so it carries the
    /// sign-in only when the rule keeps it from the entry the key was sent
    /// to; its own redirects ride RedirectAuthGuard.
    static func endSession(_ session: Resolved, token: String, headers: [String: String]) {
        let playlistURL = session.playlistURL
        guard !DispatcharrRequestGate.shared.isHeldServer(playlistURL) else { return }
        guard var comps = URLComponents(url: playlistURL, resolvingAgainstBaseURL: false) else { return }
        comps.path = "/api/proxy/hls/sessions/\(token)/"
        comps.query = nil
        guard let url = comps.url else { return }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "DELETE"
        let send = RedirectAuthPolicy.keepsSignIn(from: session.entry, to: url)
            ? headers : RedirectAuthPolicy.withoutSignIn(headers)
        for (k, v) in withUserAgent(send) { request.setValue(v, forHTTPHeaderField: k) }
        let task = URLSession.shared.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            debugLog("[FORCE-HLS] session end token=\(token.prefix(8))... status=\(status)\(error.map { " error=\($0.localizedDescription)" } ?? "")")
        }
        task.delegate = RedirectAuthGuard.shared
        task.resume()
    }

    private final class ResolveBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Outcome, Never>?
        init(_ c: CheckedContinuation<Outcome, Never>) { cont = c }
        func finish(_ r: Outcome) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(returning: r)
        }
    }

    private final class ResolveDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let entry: URL
        private let done: @Sendable (Outcome) -> Void
        private var reported = false
        private var head = Data()
        init(entry: URL, done: @escaping @Sendable (Outcome) -> Void) {
            self.entry = entry; self.done = done
        }
        private func report(_ r: Outcome) {
            guard !reported else { return }
            reported = true
            done(r)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            let token = response.value(forHTTPHeaderField: tokenHeader)
            // A same-host http Location from an https entry (Dispatcharr
            // behind a TLS proxy it does not trust) is played as https with
            // the sign-in (RedirectAuthPolicy.tlsUpgraded), so AVPlayer gets
            // the https playlist and its headers.
            let upgraded = RedirectAuthPolicy.hasSignIn(task.originalRequest)
                ? RedirectAuthPolicy.tlsUpgraded(request.url, previous: response.url, original: entry) : nil
            if let target = upgraded ?? request.url, HLSCapabilityStore.redirectLooksLikeHLS(target) {
                report(.hls(Resolved(playlistURL: target, token: token, status: response.statusCode, entry: entry)))
            } else {
                // Redirect stream profile: the 302 goes to the raw provider
                // stream. Not followed (no extra upstream connection).
                let path = request.url?.path.lowercased() ?? ""
                let why = path.hasSuffix(".ts")
                    ? "entry 302 target path ends in .ts"
                    : "entry 302 target is not an HLS playlist"
                debugLog("[FORCE-HLS] entry 302 went to a non-HLS target \(request.url?.absoluteString ?? "-")")
                report(.notHLS(why))
            }
            completionHandler(nil)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !reported { debugLog("[FORCE-HLS] entry answered \(status) with no redirect") }
            if (200..<300).contains(status), !reported {
                if (response.url?.path.lowercased() ?? "").hasSuffix(".ts") {
                    report(.notHLS("entry final URL path ends in .ts"))
                    completionHandler(.cancel)
                    return
                }
                // Peek at the first bytes: a playlist starts with #EXTM3U.
                completionHandler(.allow)
                return
            }
            report(.unknown)
            completionHandler(.cancel)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !reported else { dataTask.cancel(); return }
            head.append(data)
            let marker = Data("#EXTM3U".utf8)
            // Tolerate a UTF-8 BOM ahead of the tag.
            var body = head
            if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
            if body.count >= marker.count {
                if body.starts(with: marker) {
                    report(.unknown)
                } else {
                    report(.notHLS("first bytes are not #EXTM3U"))
                }
                dataTask.cancel()
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error, !reported { debugLog("[FORCE-HLS] entry request failed: \(error.localizedDescription)") }
            if !reported, !head.isEmpty { report(.notHLS("first bytes are not #EXTM3U")) }
            report(.unknown)
        }
    }
}

/// Force HLS (developer): channels whose HLS entry proved not to be HLS
/// (Redirect stream profile), or whose HLS copy AVPlayer could not render
/// (HEVC in TS segments: ready with audio and no video track). The next
/// tune of the channel goes straight to the TS remuxer. Remembered across
/// launches for 24 h: in-memory only, every launch replayed the direct
/// attempt on the same HEVC channels (iPhone 2026-11-04 16:23 ESPN HD,
/// 2026-11-05 09:40 ESPN HD, 2026-11-06 16:05 ESPN UHD), each a 3.5 s
/// detour with a burst of audio before the fallback.
@MainActor
enum ForceHLSNotHLSMemory {
    private static let defaultsKey = "forceHLSNotHLSMemory.v1"
    static let ttl: TimeInterval = 24 * 3600
    /// key -> expiry (seconds since 1970)
    private static var entries: [String: Double] = load()

    private static func load() -> [String: Double] {
        let raw = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        return raw.filter { $0.value > now }
    }
    private static func save() {
        UserDefaults.standard.set(entries, forKey: defaultsKey)
    }

    private static func key(_ url: URL) -> String {
        LiveConnectionRegistry.key(for: removingHLSOutputFormat(url))
    }
    static func remember(_ url: URL, channelID: String) {
        let expiry = Date().timeIntervalSince1970 + ttl
        entries[key(url)] = expiry
        if !channelID.isEmpty { entries["id:" + channelID] = expiry }
        save()
    }
    static func contains(_ url: URL, channelID: String) -> Bool {
        let now = Date().timeIntervalSince1970
        func live(_ k: String) -> Bool { (entries[k] ?? 0) > now }
        return live(key(url)) || (!channelID.isEmpty && live("id:" + channelID))
    }
}

/// Single-connection invariant for live channel URLs (stream_limit 1 field
/// bug, 2026-09-15): Dispatcharr counts every concurrent GET to
/// /proxy/ts/stream/<uuid> against the user's stream_limit and terminates
/// the OLDER client, and with shutdown delay 0 the channel then stops and
/// answers 503 "Channel is stopping". Every app-side connection to a live
/// channel URL registers here. Keyed by scheme+host+port+path (query
/// dropped: `?output_format=hls` / `mpegts` is the same channel server-side).
///
/// A connection that is being torn down is marked `closing` synchronously
/// by its owner; a new ingest to the same channel waits (bounded) for the
/// closing one to unregister before it opens, so a cancel-then-start never
/// overlaps. Any overlap that still happens is logged as `[SINGLE-CONN]`.
final class LiveConnectionRegistry: @unchecked Sendable {
    static let shared = LiveConnectionRegistry()

    private struct Entry { let owner: String; var closing: Bool }
    private let cond = NSCondition()
    private var entries: [UUID: (key: String, entry: Entry)] = [:]

    static func key(for url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        return c.url?.absoluteString ?? url.absoluteString
    }

    /// True while any connection (open or closing) to this channel exists.
    func hasConnection(to url: URL) -> Bool {
        let key = Self.key(for: url)
        cond.lock(); defer { cond.unlock() }
        return entries.values.contains { $0.key == key }
    }

    /// True while ANY live connection is registered. stream_limit counts
    /// per user across channels, so a probe must not run beside any of them.
    var hasAnyConnection: Bool {
        cond.lock(); defer { cond.unlock() }
        return !entries.isEmpty
    }

    /// Blocks the CALLING queue (never main) until every CLOSING connection
    /// to `url` has unregistered, up to `timeout`.
    func waitForClosing(_ url: URL, timeout: TimeInterval) {
        waitForRelease(url, timeout: timeout, includeOpen: false)
    }

    /// Blocks the CALLING queue (never main) until NO connection to `url`
    /// is registered, open or closing, up to `timeout`. The overlap guard:
    /// a second ingest to a channel the app already holds waits for the
    /// first to go instead of opening beside it (device 2026-11-03
    /// 18:03:20 and 18:03:22, Multiview rebuilt its tiles and each new
    /// tile opened while the old tile's ingest was still registered open).
    /// Returns true when the channel is free.
    @discardableResult
    func waitForRelease(_ url: URL, timeout: TimeInterval, includeOpen: Bool = true) -> Bool {
        let key = Self.key(for: url)
        let deadline = Date().addingTimeInterval(timeout)
        let held: () -> Bool = { [unowned self] in
            entries.values.contains { $0.key == key && (includeOpen || $0.entry.closing) }
        }
        let started = Date()
        cond.lock()
        var waited = false
        while held() {
            waited = true
            if !cond.wait(until: deadline) { break }
        }
        let still = entries.values.filter { $0.key == key && (includeOpen || $0.entry.closing) }
            .map { "\($0.entry.owner)\($0.entry.closing ? "(closing)" : "(open)")" }
        cond.unlock()
        if waited {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            debugLog("[SINGLE-CONN] waited \(ms) ms for the previous connection to "
                + "\(URL(string: key)?.path ?? key) to go"
                + (still.isEmpty ? "" : " (timed out, still registered: \(still.joined(separator: ", ")))"))
        }
        return still.isEmpty
    }

    /// Register a new connection; logs an overlap when another connection
    /// to the same channel is still registered.
    @discardableResult
    func open(_ url: URL, owner: String) -> UUID {
        let key = Self.key(for: url)
        let id = UUID()
        cond.lock()
        let others = entries.values.filter { $0.key == key }
            .map { "\($0.entry.owner)\($0.entry.closing ? "(closing)" : "(open)")" }
        entries[id] = (key, Entry(owner: owner, closing: false))
        cond.unlock()
        if !others.isEmpty {
            debugLog("[SINGLE-CONN] overlap detected: \(owner) opening \(URL(string: key)?.path ?? key) "
                + "while \(others.joined(separator: ", ")) still registered")
        }
        return id
    }

    func markClosing(_ id: UUID?) {
        guard let id else { return }
        cond.lock()
        entries[id]?.entry.closing = true
        cond.unlock()
    }

    func close(_ id: UUID?) {
        guard let id else { return }
        cond.lock()
        entries[id] = nil
        cond.broadcast()
        cond.unlock()
    }
}

/// A live stream the app stopped on purpose and will not restart by
/// itself: a Dispatcharr connection-limit refusal, or a stream the server
/// ended again right after the one automatic reconnect. The player shows
/// the title and message with a Retry button; nothing retries on its own.
struct LiveStopNotice: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// HTTP 429 "Stream limit exceeded": the user's own session limit.
        case userStreamLimit
        /// HTTP 503 "All active M3U profiles have reached maximum
        /// connection limits": every provider profile is at max_streams.
        case providerLimit
        /// Clean end again within 60 s of the automatic reconnect.
        case streamEnded
        /// A stream 429 lockout that outlasted the automatic retries.
        case rateLimited
        /// A stream 401 whose key the broker holds as rejected (2026-11-10).
        case keyRejected
        /// A held profile's stream, refused before it opened (ProfileHostHold, item 15).
        case profileHeld
    }
    let kind: Kind
    /// Empty for the rate-limit card: its one line is the message.
    let title: String
    let message: String

    /// One line for logs and the Cast failure text: "Title. Message", or the
    /// message alone when there is no title.
    var text: String { title.isEmpty ? message : "\(title). \(message)" }

    static let streamEnded = LiveStopNotice(
        kind: .streamEnded,
        title: "Stream ended",
        message: "This stream was stopped by the server. Press Retry to start it again.")

    /// Stream 429 rate limit past the retry budget: the same final copy as
    /// an API 429, naming the server's reason (stream-429-spec.md UPDATE).
    static func rateLimited(seconds: Int, reason: RateLimitReason) -> LiveStopNotice {
        LiveStopNotice(kind: .rateLimited,
                       title: "",
                       message: DispatcharrRateLimitCopy.rateLimitedMessage(seconds, reason: reason))
    }

    /// A stream 401 whose key is held as rejected: no further opens with it;
    /// the playlist's Edit Playlist prompt carries the fix.
    static let keyRejected = LiveStopNotice(
        kind: .keyRejected,
        title: DispatcharrRateLimitCopy.keyRejectedTitle,
        message: DispatcharrRateLimitCopy.keyRejectedErrorMessage)

    /// A held profile's stream (a Child after a server change): the same line
    /// as its lists, "Could not reach your Dispatcharr server" (item 15).
    static let profileHeld = LiveStopNotice(kind: .profileHeld, title: "",
                                            message: DispatcharrRequestGate.HELD_UNREACHABLE)

    /// A stream refused before it opened because its key is held: the held
    /// profile's notice when the placeholder rides [headers], else the
    /// rejected-key notice as before.
    static func heldOpen(_ headers: [String: String]) -> LiveStopNotice {
        StreamKeyGate.isProfileHeld(headers) ? .profileHeld : .keyRejected
    }

    /// Stream-limit 429 (no retry): the spec's sentence with the server's count.
    static func streamLimit(count: Int?) -> LiveStopNotice {
        LiveStopNotice(kind: .userStreamLimit,
                       title: "Too many sessions playing",
                       message: DispatcharrRateLimitCopy.streamLimitMessage(count))
    }
}

/// Dispatcharr connection-limit refusals (Android parity, cf8afe49),
/// recognized ONLY from the server's exact signals and ONLY while the
/// active playlist is a Dispatcharr Direct Connect source. Every other
/// status or body (503 "Channel is stopping", "Failed to register client",
/// "No streams assigned to channel", ...) is not a limit signal and keeps
/// its existing handling.
enum DispatcharrConnectionLimit {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _directConnectActive = false

    /// Published by ChannelStore whenever its active server changes.
    /// Readable from any queue (ingest delegates, mpv event thread).
    static var directConnectActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _directConnectActive }
        set { lock.lock(); _directConnectActive = newValue; lock.unlock() }
    }

    private static let userLimitPrefix = "Stream limit exceeded"
    private static let providerLimitPrefix = "All active M3U profiles have reached maximum connection limits"

    /// The notice for a raw response, or nil. `body` is the response body
    /// (the JSON `error` field is read out of it).
    static func fromResponse(code: Int, body: Data) -> LiveStopNotice? {
        guard code == 429 || code == 503 else { return nil }
        return fromResponse(code: code, reason: errorField(body))
    }

    /// The notice for a status plus Dispatcharr's already-extracted
    /// `error` reason, or nil.
    static func fromResponse(code: Int, reason: String?) -> LiveStopNotice? {
        guard directConnectActive,
              let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reason.isEmpty else { return nil }
        if code == 429, reason.range(of: userLimitPrefix, options: [.caseInsensitive, .anchored]) != nil {
            // stream-429-spec.md UPDATE: the spec's sentence with the server's count.
            return .streamLimit(count: Dispatcharr429.streamCount(reason))
        }
        if code == 503, reason.range(of: providerLimitPrefix, options: [.caseInsensitive, .anchored]) != nil {
            return LiveStopNotice(kind: .providerLimit,
                                  title: "Server is busy",
                                  message: "All connections for this channel are in use right now. "
                                    + "Try again in a few minutes, or contact your server administrator.")
        }
        return nil
    }

    /// The notice inside a TSHLSRemuxer ingest-failure text
    /// ("ingest failed: HTTP 429 | reason=..."), or nil.
    static func fromIngestFailure(_ text: String) -> LiveStopNotice? {
        let code: Int
        if text.contains("ingest failed: HTTP 429") { code = 429 }
        else if text.contains("ingest failed: HTTP 503") { code = 503 }
        else { return nil }
        var reason: String?
        for field in text.components(separatedBy: " | ") where field.hasPrefix("reason=") {
            reason = String(field.dropFirst("reason=".count))
        }
        return fromResponse(code: code, reason: reason)
    }

    /// JSON `error` string of a Dispatcharr error body, nil when absent.
    /// No fallback text: a match must be on the server's exact wording.
    static func errorField(_ body: Data) -> String? {
        guard !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body),
              let dict = object as? [String: Any],
              let reason = dict["error"] as? String else { return nil }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One GET that reads only what mpv cannot: the status and JSON body of a
/// refused live request. mpv (libavformat) reports every HTTP refusal as a
/// generic load failure, so after one the coordinator asks once before its
/// own retry. A 200 is cancelled at the response headers; only a 429 or 503
/// body is read (bounded). Registered with LiveConnectionRegistry, and only
/// run while mpv holds no connection (its load already failed).
final class DispatcharrLimitProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int?
    private var body = Data()
    private var finished = false
    private let completion: @Sendable (LiveStopNotice?, String) -> Void
    private var connID: UUID?

    private init(completion: @escaping @Sendable (LiveStopNotice?, String) -> Void) {
        self.completion = completion
    }

    static func run(url: URL, headers: [String: String], owner: String,
                    completion: @escaping @Sendable (LiveStopNotice?, String) -> Void) {
        guard !DispatcharrRequestGate.shared.isHeldServer(url) else {
            completion(nil, "held profile")
            return
        }
        guard DispatcharrConnectionLimit.directConnectActive else {
            completion(nil, "not Direct Connect")
            return
        }
        let probe = DispatcharrLimitProbe(completion: completion)
        probe.connID = LiveConnectionRegistry.shared.open(url, owner: owner)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
        var request = URLRequest(url: url)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        session.dataTask(with: request).resume()
        session.finishTasksAndInvalidate()
    }

    private func finish(_ notice: LiveStopNotice?, _ summary: String) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let id = connID
        lock.unlock()
        LiveConnectionRegistry.shared.close(id)
        completion(notice, summary)
    }

    /// The probe GETs the live stream URL with the stream's sign-in, and a
    /// Redirect stream profile answers it with a 302 to the provider:
    /// RedirectAuthPolicy keeps the key off that host.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(RedirectAuthPolicy.redirect(request, previous: task.currentRequest, original: task.originalRequest))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 || code == 503 {
            lock.lock(); status = code; lock.unlock()
            completionHandler(.allow)
            return
        }
        completionHandler(.cancel)
        finish(nil, "HTTP \(code)")
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        body.append(data)
        let big = body.count > 8192
        lock.unlock()
        if big { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let code = status
        let data = body
        lock.unlock()
        guard let code else {
            finish(nil, error.map { "transport: \($0.localizedDescription)" } ?? "no response")
            return
        }
        finish(DispatcharrConnectionLimit.fromResponse(code: code, body: data),
               "HTTP \(code) reason=\(DispatcharrConnectionLimit.errorField(data) ?? "none")")
    }
}

/// Clean-end reconnect policy for a live stream (Logan 2026-09-15,
/// revised). Dispatcharr's "terminate on limit exceeded" ends the oldest
/// client cleanly, so two devices that both reconnect instantly boot each
/// other. The answer is NOT to give up: a live stream is never abandoned
/// on a guess. Repeated clean ends reconnect on an escalating ladder
/// (immediate, 5 s, 15 s, 30 s, then every 60 s) with "Reconnecting"
/// showing, and the ladder resets after 60 s of healthy playback, a
/// channel change or Retry. Only VERIFIED evidence that this account is
/// at its session limit with a newer session elsewhere
/// (DispatcharrSessionLimitVerifier) stops the reconnects.
struct LiveCleanEndPolicy {
    /// Delay before reconnect attempt n (0-based); past the table, 60 s.
    static let delays: [Double] = [0, 5, 15, 30]
    static let steadyDelay: Double = 60
    /// Healthy playback this long makes the next clean end a fresh first.
    static let healthyResetSeconds: TimeInterval = 60

    /// Consecutive clean ends whose session delivered (almost) nothing,
    /// past which the reconnects stop with a notice instead of cycling
    /// the ladder forever (device 2026-11-03 17:42:44 to 17:53:38: 34
    /// closes after 188 B each, the ladder restarting every 2 minutes).
    static let emptyEndsLimit = 6
    /// A session below this many bytes counts as empty.
    static let emptySessionBytes: Int64 = 256 * 1024

    private(set) var attempts = 0
    private(set) var emptyEnds = 0
    private var lastReconnectAt: Date?

    /// Delay for the reconnect this clean end earns, escalating. Resets
    /// itself when the previous reconnect has been playing healthily for
    /// `healthyResetSeconds`. `delivered` false (the session that just
    /// ended carried no real data) counts toward `emptyEndsLimit` and
    /// never resets the ladder: time alone is not healthy playback.
    mutating func nextDelay(now: Date = Date(), delivered: Bool = true) -> Double {
        if delivered {
            emptyEnds = 0
            if let at = lastReconnectAt, now.timeIntervalSince(at) >= Self.healthyResetSeconds {
                attempts = 0
            }
        } else {
            emptyEnds += 1
        }
        let delay = attempts < Self.delays.count ? Self.delays[attempts] : Self.steadyDelay
        attempts += 1
        lastReconnectAt = now
        return delay
    }

    /// True for the FIRST clean end of a tune: reconnect immediately, as
    /// the app always has, and do not spend a verification round trip.
    var isFirstEnd: Bool { attempts == 0 }

    /// When the reconnect this clean end follows was started (the session
    /// whose end we are judging), for the verifier's "newer session" test.
    var lastReconnectStartedAt: Date? { lastReconnectAt }

    /// True once `emptyEndsLimit` empty sessions ended in a row.
    var emptyEndsExhausted: Bool { emptyEnds >= Self.emptyEndsLimit }

    mutating func reset() {
        attempts = 0
        emptyEnds = 0
        lastReconnectAt = nil
    }
}

/// Verifies, against Dispatcharr itself, that this account is at its
/// concurrent-session limit with a session opened elsewhere after ours.
/// The ONLY evidence that turns repeated clean ends into a stop. Reads
/// `/api/accounts/users/me/` (id + stream_limit) and `/proxy/ts/status`
/// (every running channel's clients, with user_id and connected_at, from
/// apps/proxy/live_proxy/channel_status.py). `/proxy/ts/status` is
/// IsAdmin-gated, so a non-admin account simply cannot verify: 401/403,
/// a transport failure or an unexpected shape all mean "unverifiable",
/// and the caller keeps reconnecting on its backoff ladder.
@MainActor
enum DispatcharrSessionLimitVerifier {
    enum Verdict {
        /// Verified: at or above stream_limit, with a newer session on
        /// another client. The stream may stop until Retry.
        case atLimit(String)
        /// Verified otherwise: keep reconnecting.
        case notAtLimit(String)
        /// Nothing could be read: keep reconnecting. Never a stop.
        case unverifiable(String)

        var logText: String {
            switch self {
            case .atLimit(let d): return "AT LIMIT (\(d))"
            case .notAtLimit(let d): return "not at limit (\(d))"
            case .unverifiable(let d): return "unverifiable (\(d))"
            }
        }
    }

    /// `sessionStartedAt` is when the session that just ended was opened;
    /// only a client that connected AFTER it counts as the newer session
    /// that took our slot.
    static func verify(sessionStartedAt: Date) async -> Verdict {
        guard DispatcharrConnectionLimit.directConnectActive else {
            return .unverifiable("not a Direct Connect playlist")
        }
        guard let api = SwitchStreamFlow.makeAPI(server: ChannelStore.shared.activeServer) else {
            return .unverifiable("no Dispatcharr API for the active playlist")
        }
        let me: DispatcharrUserLimits
        do {
            me = try await api.getCurrentUserLimits()
        } catch {
            return .unverifiable("users/me failed: \(error)")
        }
        guard me.id >= 0 else { return .unverifiable("users/me carried no id") }
        guard me.streamLimit > 0 else {
            return .notAtLimit("account has no stream limit")
        }
        let status: DispatcharrLiveProxyStatus
        do {
            status = try await api.getLiveProxyStatus()
        } catch {
            return .unverifiable("proxy status failed (admin only): \(error)")
        }
        let mineID = String(me.id)
        var mine: [DispatcharrLiveProxyStatus.Client] = []
        for channel in status.channels {
            mine.append(contentsOf: channel.clients.filter { $0.userID == mineID })
        }
        let newer = mine.filter { ($0.connectedAt ?? 0) > sessionStartedAt.timeIntervalSince1970 }
        let detail = "sessions=\(mine.count)/\(me.streamLimit) newerThanOurs=\(newer.count)"
        if mine.count >= me.streamLimit, !newer.isEmpty {
            return .atLimit(detail)
        }
        return .notAtLimit(detail)
    }
}

// Casting rework P2: the Dispatcharr progressive-fMP4 helpers
// (webCastStreamURL + castWebOutputProfileID) that used to live here are
// gone. The web receiver stuttered on that URL every 10-15 s because a
// progressive live stream has no manifest clock; the phone-local cast
// HLS proxy (Networking/CastHLSProxy) replaces it and works for
// non-Dispatcharr sources too. Same deletion Android made.

/// TEST (branch test/avplayer-hls-engine): per-host capability cache for
/// Dispatcharr's native HLS output. Probes a real stream URL with
/// `output_format=hls` WITHOUT following redirects: a 302 means the
/// server segments HLS natively (the new feature), a 200 with raw TS
/// means an older server that ignored the parameter. Results persist
/// across launches (the answer rarely changes) and are re-verified in
/// the background once per session, so the first-ever play on a server
/// uses the fallback path and every later session routes directly.
@MainActor
final class HLSCapabilityStore: NSObject {
    static let shared = HLSCapabilityStore()

    private static let defaultsKey = "playback.hlsCapableHosts"
    /// Persisted verdicts, BOTH ways: host key -> (capable, checkedAt).
    /// Apple TV review 2026-09-11 (session.txt:259-261, 724-728,
    /// 1568-1570): only the capable set was persisted, so a server that
    /// answers "no native HLS" was re-probed on EVERY cold launch and the
    /// tune paid 1537 ms of blocking probe five launches in a row. A
    /// negative verdict now survives the launch and is re-checked after
    /// the TTL, so a server that GAINS HLS support is picked up within a
    /// week.
    private static let verdictsKey = "playback.hlsVerdicts"
    private static let verdictTTL: TimeInterval = 7 * 24 * 60 * 60
    private var capable: Set<String>
    /// Host key -> when the verdict was recorded (either direction).
    private var checkedAt: [String: Date] = [:]
    private var probedThisSession: Set<String> = []
    private var inFlight: Set<String> = []
    /// A probe skipped because its channel had a live connection; retried
    /// by `runDeferredProbeIfIdle` once the playback session has ended.
    private var deferredProbe: (url: URL, headers: [String: String])?

    /// Tune-time entry point: remember the probe instead of firing it. The
    /// tune is about to open (or already opened, via LivePrewarm) its own
    /// connection to this channel, so probing now is a second GET.
    func deferProbe(streamURL: URL, headers: [String: String]) {
        guard let key = hostKey(streamURL),
              !probedThisSession.contains(key),
              !inFlight.contains(key) else { return }
        if deferredProbe == nil {
            debugLog("[SINGLE-CONN] HLS capability probe deferred to session end (\(key))")
        }
        deferredProbe = (streamURL, headers)
    }

    /// Called after a playback session exits. Waits a few seconds so the
    /// torn-down ingest is fully gone, then probes only if NOTHING is
    /// connected to that channel (a new tune in the meantime re-defers).
    func runDeferredProbeIfIdle() {
        guard deferredProbe != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, let d = self.deferredProbe,
                  MultiviewStore.shared.tiles.isEmpty,
                  !LiveConnectionRegistry.shared.hasAnyConnection,
                  !LivePrewarm.shared.hasPending else { return }
            self.deferredProbe = nil
            self.probeIfNeeded(streamURL: d.url, headers: d.headers)
        }
    }

    private override init() {
        capable = Set(UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? [])
        super.init()
        loadVerdicts()
    }

    /// Rehydrate the two-way verdict table. Entries past the TTL are
    /// dropped so they re-probe; a positive entry also re-seeds `capable`
    /// for the legacy key's readers.
    private func loadVerdicts() {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.verdictsKey) else { return }
        let now = Date()
        for (key, value) in raw {
            guard let entry = value as? [String: Any],
                  let isCapable = entry["capable"] as? Bool,
                  let at = entry["checkedAt"] as? Double else { continue }
            let date = Date(timeIntervalSince1970: at)
            guard now.timeIntervalSince(date) < Self.verdictTTL else { continue }
            checkedAt[key] = date
            if isCapable { capable.insert(key) } else { capable.remove(key) }
            // A live verdict answers this session without any network.
            probedThisSession.insert(key)
        }
    }

    private func persistVerdicts() {
        var raw: [String: [String: Any]] = [:]
        for (key, date) in checkedAt {
            raw[key] = ["capable": capable.contains(key),
                        "checkedAt": date.timeIntervalSince1970]
        }
        UserDefaults.standard.set(raw, forKey: Self.verdictsKey)
        UserDefaults.standard.set(Array(capable), forKey: Self.defaultsKey)
    }

    private func hostKey(_ url: URL) -> String? {
        guard let host = url.host else { return nil }
        return "\(host):\(url.port ?? (url.scheme == "https" ? 443 : 80))"
    }

    func isCapable(_ url: URL) -> Bool {
        guard let key = hostKey(url) else { return false }
        return capable.contains(key)
    }

    /// Playback proved the host does NOT serve HLS for the upgrade URL
    /// (AVPlayer -11850 on the redirect target). Drop it so the next tune
    /// takes the remux path; a later session re-probes.
    func markNotCapable(_ url: URL) {
        guard let key = hostKey(url), capable.contains(key) else { return }
        capable.remove(key)
        checkedAt[key] = Date()
        probedThisSession.insert(key)
        persistVerdicts()
        debugLog("[HLS-CAP] \(key) -> no native HLS (playback proved the redirect target is not HLS)")
    }

    /// A redirect only counts as native HLS when it points at a playlist.
    /// Field log 2026-09-03 (iPhone, Dispatcharr on LAN): a channel on a
    /// Redirect stream profile also answers 302, straight to the raw
    /// upstream TS; treating any 302 as capable handed that TS to
    /// AVPlayer as direct HLS (-11850 "server not correctly configured").
    nonisolated static func redirectLooksLikeHLS(_ location: URL?) -> Bool {
        guard let location else { return false }
        let path = location.path.lowercased()
        let query = (location.query ?? "").lowercased()
        return path.hasSuffix(".m3u8") || path.contains("/hls/")
            || query.contains("output_format=hls")
    }

    /// Fire-and-forget probe using the channel URL the user just played.
    /// Cheap on the server: the connection is cancelled at the response
    /// HEADERS (a non-capable server would otherwise stream endless TS),
    /// and any briefly-started channel is reaped by the ghost window.
    func probeIfNeeded(streamURL: URL, headers: [String: String]) {
        guard !DispatcharrRequestGate.shared.isHeldServer(streamURL) else { return }
        guard let key = hostKey(streamURL),
              !probedThisSession.contains(key),
              !inFlight.contains(key) else { return }
        // stream_limit 1 root cause (2026-09-15): this probe is a real GET to
        // the SAME channel the tune is opening (only the query differs).
        // Fired at press it landed ~1 s after the warm ingest, Dispatcharr
        // terminated the warm ingest for the user's stream_limit, then the
        // probe cancelled itself at the headers, leaving zero clients: the
        // channel stopped and every retry got 503 "Channel is stopping".
        // Never probe a channel that has a connection; defer until the
        // session is over and nothing is connected.
        if LiveConnectionRegistry.shared.hasAnyConnection
            || LivePrewarm.shared.hasPending
            || !MultiviewStore.shared.tiles.isEmpty {
            deferredProbe = (streamURL, headers)
            debugLog("[SINGLE-CONN] HLS capability probe deferred: channel connection open")
            return
        }
        inFlight.insert(key)

        let probeURL = appendingHLSOutputFormat(streamURL)
        var request = URLRequest(url: probeURL)
        request.timeoutInterval = 6
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }

        let connID = LiveConnectionRegistry.shared.open(streamURL, owner: "hls-probe")
        let delegate = ProbeDelegate { [weak self] status, location in
            LiveConnectionRegistry.shared.close(connID)
            let hls = Self.redirectLooksLikeHLS(location)
            Task { @MainActor [weak self] in
                self?.record(status: status, redirectIsHLS: hls, for: key)
            }
        }
        let session = URLSession(configuration: .ephemeral,
                                 delegate: delegate,
                                 delegateQueue: nil)
        session.dataTask(with: request).resume()
        session.finishTasksAndInvalidate()
    }

    /// Thread-safe one-shot holder for the blocking probe's status. The
    /// semaphore orders the background write before the main-thread read;
    /// the lock guards against a late/duplicate delegate callback.
    private final class ProbeStatusBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var hls = false
        func store(_ v: Int, hls h: Bool) { lock.lock(); value = v; hls = h; lock.unlock() }
        func load() -> (status: Int, hls: Bool) { lock.lock(); defer { lock.unlock() }; return (value, hls) }
    }

    /// Synchronous, time-boxed capability probe for the engine-lock path.
    /// `resolveEngine` locks the session engine synchronously (it runs
    /// inside `enterMultiview`), so it must know HLS capability BEFORE it
    /// returns. The async `probeIfNeeded` cannot do that: it fires the
    /// probe and reads the cache the same instant, so the first play of an
    /// HLS-capable server is decided from an empty cache and routes to the
    /// remux path (which dead-ends on HEVC) instead of direct AVPlayer.
    /// This variant returns instantly when the host is already cached or
    /// was probed this session (no network, no block); otherwise it runs
    /// the SAME probe and waits up to `timeout` for the answer. The
    /// semaphore is signalled from the URLSession's OWN background delegate
    /// queue, never `@MainActor`, so a blocked main thread cannot starve
    /// the signal: no deadlock. A timeout leaves the host un-probed so a
    /// later play retries, and never blocks beyond the cap. On a LAN server
    /// the 302 returns in milliseconds.
    func probeBlocking(streamURL: URL, headers: [String: String], timeout: TimeInterval = 1.5) -> Bool {
        guard !DispatcharrRequestGate.shared.isHeldServer(streamURL) else { return false }
        guard let key = hostKey(streamURL) else { return false }
        if probedThisSession.contains(key) || capable.contains(key) {
            return capable.contains(key)
        }
        guard !inFlight.contains(key) else { return capable.contains(key) }
        inFlight.insert(key)

        let probeURL = appendingHLSOutputFormat(streamURL)
        var request = URLRequest(url: probeURL)
        request.timeoutInterval = timeout
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }

        let sem = DispatchSemaphore(value: 0)
        let box = ProbeStatusBox()
        let delegate = ProbeDelegate { status, location in
            box.store(status, hls: Self.redirectLooksLikeHLS(location))
            sem.signal()
        }
        let session = URLSession(configuration: .ephemeral,
                                 delegate: delegate,
                                 delegateQueue: nil)
        session.dataTask(with: request).resume()
        session.finishTasksAndInvalidate()

        let waited = sem.wait(timeout: .now() + timeout)
        let (status, hls) = box.load()
        if waited == .success, status != 0 {
            record(status: status, redirectIsHLS: hls, for: key)   // real answer: cache + persist
        } else {
            // Timed out / no answer. Mark the host probed FOR THIS
            // SESSION anyway (review 2026-09-11 section 1 proposal 2,
            // session.txt:259-261): leaving it unmarked meant the same
            // process blocked for the full timeout again on the very next
            // tune. Nothing is persisted, so the next launch re-probes.
            inFlight.remove(key)
            probedThisSession.insert(key)
            debugLog("[HLS-CAP] \(key) -> probe timed out; assuming no native HLS for this session")
        }
        return capable.contains(key)
    }

    private func record(status: Int, redirectIsHLS: Bool, for key: String) {
        inFlight.remove(key)
        // A refusal (429 session limit, 5xx busy/stopping) says nothing
        // about HLS support: never cache a verdict from it, and never
        // surface a limit notice from a probe. Re-probed on a later session.
        if status == 429 || (500...599).contains(status) {
            debugLog("[HLS-CAP] \(key) -> probe refused (status \(status)); no verdict recorded")
            probedThisSession.insert(key)
            return
        }
        probedThisSession.insert(key)
        let wasCapable = capable.contains(key)
        if status == 302 || status == 301 {
            // Only a redirect INTO a playlist is the native-HLS contract.
            if redirectIsHLS { capable.insert(key) } else { capable.remove(key) }
        } else if status != 0 {
            // Definitive non-redirect answer: not capable.
            capable.remove(key)
        }
        // status == 0 (network error): keep the cached answer.
        // Persist the verdict in BOTH directions with its timestamp
        // (review 2026-09-11 section 1 proposal 2) - a "no native HLS"
        // answer is as valuable as a positive one and used to be thrown
        // away at every launch.
        if status != 0 {
            checkedAt[key] = Date()
            persistVerdicts()
        } else if capable.contains(key) != wasCapable {
            persistVerdicts()
        }
        debugLog("[HLS-CAP] \(key) -> \(capable.contains(key) ? "HLS capable" : "no native HLS") (status \(status))")
    }

    /// Captures the FIRST status the server gives and stops there:
    /// refuses the redirect (so a capable server's 302 is observable)
    /// and cancels the body (so a non-capable server's endless TS
    /// stream never flows). Reports exactly once.
    ///
    /// @unchecked Sendable: URLSession delegates must be Sendable on
    /// current SDKs; `reported` is only touched from the session's
    /// serial delegate queue, so access is serialized by construction.
    private final class ProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let onStatus: @Sendable (Int, URL?) -> Void
        private var reported = false
        init(onStatus: @escaping @Sendable (Int, URL?) -> Void) { self.onStatus = onStatus }

        private func report(_ status: Int, location: URL? = nil) {
            guard !reported else { return }
            reported = true
            onStatus(status, location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            report(response.statusCode, location: request.url)
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            report((response as? HTTPURLResponse)?.statusCode ?? 0)
            completionHandler(.cancel)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            // Network failure before any response: report unknown.
            report(0)
        }
    }
}

// MARK: - Shared Date Parser
/// Cached Xtream date parser, avoids creating a DateFormatter per call.
enum XtreamDateParser {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    static func parse(_ s: String) -> Date? {
        if let ts = Double(s) {
            return ts > 2_000_000_000_000
                ? Date(timeIntervalSince1970: ts / 1000)
                : Date(timeIntervalSince1970: ts)
        }
        return formatter.date(from: s)
    }
}

// MARK: - API Error
/// A Dispatcharr non-2xx with the server's own error text, when it sent one.
struct DispatcharrHTTPFailure: LocalizedError {
    let status: Int
    let reason: String?
    var errorDescription: String? {
        if let reason, !reason.isEmpty { return "HTTP \(status): \(reason)" }
        return "HTTP \(status)"
    }
}

enum APIError: LocalizedError {
    case invalidURL
    case unauthorized
    /// HTTP 403 with the server's own explanation when it gave one.
    ///
    /// 401 and 403 used to collapse into `.unauthorized` on the Xtream path,
    /// which then told EVERY user to fix a Dispatcharr Admin API Key -- advice
    /// that is meaningless on a plain Xtream Codes playlist, where no API key
    /// exists (Logan, 2026-08-11). Worse, it actively misdirects: the 403 that
    /// prompted this was crx.watch's Cloudflare bot protection answering
    /// `[Bot-Protection]: You are banned for repeated abuse`, i.e. the
    /// credentials were perfect and the IP was blocked. 403 now carries the
    /// server's reason. The Dispatcharr validator keeps throwing
    /// `.unauthorized`, where the API-key advice is genuinely correct.
    case forbidden(String?)
    case serverError(Int)
    case decodingError(Error)
    case networkError(Error)
    case invalidResponse
    case timeout
    /// A 2xx that carried nothing. Distinct from `.invalidResponse` because
    /// the request succeeded at the HTTP level and the failure is entirely on
    /// the server side, so the advice the user needs is different.
    ///
    /// Discord (di5cord20 + Matschi, 2026-08-09): a tuliprox Xtream Codes
    /// playlist connects, verifies, saves and then shows ZERO channels, on
    /// two different boxes, surviving force-close / cache clear / reboot,
    /// while the same credentials load fully elsewhere. tuliprox answers ANY
    /// m3u failure with an empty 204 (`backend/src/api/endpoints/m3u_api.rs`
    /// maps its whole `Err` arm to `StatusCode::NO_CONTENT`), and 204 is
    /// inside `200...299`, so the empty download read as a successful fetch
    /// of an empty playlist. Nothing in the app could tell the user anything.
    case emptyResponse(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL:           return "Invalid server URL"
        case .unauthorized:         return "Invalid credentials, your API key was not found on the server. Go to Settings → your server → Admin API Key and verify it matches an Admin user's API Key in Dispatcharr → System → Users → Edit User → API & XC."
        case .forbidden(let reason):
            if let reason, !reason.isEmpty {
                return "Access denied (403), the server said: \(reason)"
            }
            return "Access denied (403), the server refused this request. Your credentials may be fine: providers commonly return 403 when the plan does not cover this, or when they are rate-limiting or have blocked your IP."
        case .serverError(let c):
            switch c {
            case 404: return "Endpoint not found (404), verify your server URL"
            case 429: return "Rate limited (429), too many requests, try again shortly"
            case 500: return "Internal server error (500), check your server logs"
            case 502: return "Bad gateway (502), your server's reverse proxy is failing"
            case 503: return "Server temporarily unavailable (503), your server may be starting up or restarting. Tap Try Again in a moment."
            case 504: return "Gateway timeout (504), your server is not responding in time"
            default:  return "Server error (\(c))"
            }
        case .decodingError(let e):
            // Include underlying decoding details when available (trimmed).
            let msg = e.localizedDescription
            if msg.isEmpty { return "Failed to parse server response" }
            let trimmed = String(msg.prefix(500))
            return "Failed to parse server response: \(trimmed)"
        case .networkError(let e):  return "Network error: \(e.localizedDescription)"
        case .invalidResponse:      return "Unexpected response from server"
        case .emptyResponse(let c):
            if c == 204 {
                return "The server accepted the request but returned no data (HTTP 204). That usually means it could not build the playlist for these credentials: check the username and password, and that this device is allowed to connect."
            }
            return "The server returned an empty response (HTTP \(c))"
        case .timeout:              return "Connection timed out"
        }
    }
}

// MARK: - Xtream Codes API
struct XtreamCodesAPI {
    let baseURL: String
    let username: String
    let password: String

    // Shared session, reused across all calls (avoid creating a new URLSession per request).
    // 20s per-request idle timeout: a dead Docker container / unreachable host
    // should surface an error well inside 20 seconds, not the 60s Apple default.
    // 300s resource timeout covers legitimately-large EPG / VOD payloads for
    // servers with 10K+ channels.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        // GH Android#124: never answer a channel or guide call from
        // URLCache.shared (see M3UParser.session).
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // NO total-resource cap. timeoutIntervalForResource budgets the ENTIRE
        // transfer, so on a provider-sized payload it silently becomes a
        // MINIMUM BANDWIDTH requirement rather than a liveness check. Measured
        // 2026-08-10 on a real panel: get_live_streams is 23.7MB (53.6k
        // channels), and a panel a few times larger is ordinary. The 20s
        // timeoutIntervalForRequest above is the correct guard - it is an IDLE
        // timeout, so a dead host still fails in 20s while a slow-but-alive
        // link is allowed to finish. Same reasoning as PlaylistParsers.session,
        // which has always omitted the resource cap.
        config.timeoutIntervalForResource = .infinity
        return URLSession(configuration: config)
    }()
    private static let largeLibrarySession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        // This session fetches the FULL VOD and series libraries. On the panel
        // measured 2026-08-10 those are 99MB (194k movies) and 65MB (44.7k
        // series); the old 180s cap demanded ~4.4 Mbit/s sustained or the
        // library download died part-way. Providers this size are normal for
        // anyone not running Dispatcharr, so the cap is removed here for the
        // same reason as above; the 30s idle timeout still fails a dead host.
        config.timeoutIntervalForResource = .infinity
        return URLSession(configuration: config)
    }()
    private var session: URLSession { Self.session }

    /// Reusable decoder. v1.6.22: previously every decode call
    /// allocated a fresh `JSONDecoder()`. JSONDecoder is thread-safe
    /// for concurrent `decode(...)` so a single static instance is fine.
    private static let jsonDecoder = JSONDecoder()

    // MARK: - Account Info / Verify
    /// The bare Xtream handshake: credentials only, NO `action` parameter.
    ///
    /// This used to send `action=""`. Most panels ignore an empty action and
    /// answer with the account payload anyway, but not all: crx.watch returns
    /// a ZERO-BYTE body for `&action=` and the full `user_info` JSON when the
    /// parameter is absent entirely (measured 2026-08-10). The empty body then
    /// failed to decode and surfaced as "Failed to parse server response: The
    /// data couldn't be read because it isn't in the correct format" on Test
    /// Connection, with a perfectly good account behind it. Android's
    /// equivalent (XtreamCodesApi.getServerTimezone) has always omitted the
    /// parameter, which is why the same credentials verified there.
    func verifyConnection() async throws -> XtreamAccountInfo {
        let url = try buildURL(path: "/player_api.php", params: [:])
        let (data, response) = try await loggedData(from: url)
        try validate(response: response, data: data)
        // An empty 200 is a failure the decoder would otherwise report as a
        // format error, sending users to look at the wrong thing entirely.
        guard !data.isEmpty else {
            throw APIError.emptyResponse((response as? HTTPURLResponse)?.statusCode ?? 200)
        }
        return try decode(XtreamAccountInfo.self, from: data)
    }

    // MARK: - Live TV Categories
    func getLiveCategories() async throws -> [XtreamCategory] {
        let url = try buildURL(path: "/player_api.php", params: ["action": "get_live_categories"])
        let (data, response) = try await loggedData(from: url)
        try validate(response: response)
        return try decode([XtreamCategory].self, from: data)
    }

    // MARK: - Live Streams
    func getLiveStreams(categoryID: String? = nil) async throws -> [XtreamStream] {
        var params: [String: String] = ["action": "get_live_streams"]
        if let id = categoryID { params["category_id"] = id }
        let url = try buildURL(path: "/player_api.php", params: params)
        let (data, response) = try await loggedData(from: url)
        try validate(response: response)
        return try decode([XtreamStream].self, from: data)
    }

    // MARK: - VOD Categories
    func getVODCategories() async throws -> [XtreamCategory] {
        let url = try buildURL(path: "/player_api.php", params: ["action": "get_vod_categories"])
        let (data, response) = try await loggedData(from: url)
        try validate(response: response)
        try Self.requireJSONBody(data, action: "categories")
        // Some panels return false/null/object for missing categories, treat as empty
        return (try? decode([XtreamCategory].self, from: data)) ?? []
    }

    // MARK: - VOD Streams
    func getVODStreams(categoryID: String? = nil) async throws -> [XtreamVODItem] {
        var params: [String: String] = ["action": "get_vod_streams"]
        if let id = categoryID { params["category_id"] = id }
        let url = try buildURL(path: "/player_api.php", params: params)
        // A full VOD library runs to tens of MB. Stream it to a temp file and
        // decode from a memory-mapped read so the whole body is never resident
        // in RAM at once (Android GH #26/#31 parity). v1.6.10: HTTPRouter so
        // HSTS-preloaded TLD HTTP URLs work.
        let (tempURL, response) = try await HTTPRouter.download(from: url, using: Self.largeLibrarySession)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try validate(response: response)
        let data = try Data(contentsOf: tempURL, options: .mappedIfSafe)
        try Self.requireJSONBody(data, action: "the movie library")
        // Some panels return false/null/object for empty or unavailable VOD, treat as empty
        if let items = try? decode([XtreamVODItem].self, from: data) { return items }
        DebugLogger.shared.log("XC get_vod_streams: non-array response (\(data.count) bytes), treating as empty",
                               category: "VOD", level: .warning)
        return []
    }

    /// Whether a response body is plausibly the JSON these endpoints return.
    ///
    /// Panels legitimately answer an EMPTY library with `false`, `null` or an
    /// object, and that has always been treated as "no items" -- keep that. What
    /// must NOT be silently swallowed is a body that is not JSON at all: a
    /// plain-text error, an HTML challenge page, a rate-limit notice. Those
    /// used to decode to nil and surface as a blank On Demand tab that looked
    /// exactly like an account with no movies.
    ///
    /// Real case, 2026-08-10: a provider started answering every endpoint with
    /// `[Bot-Protection]: You are banned for repeated abuse`. Note it STARTS
    /// WITH `[`, so "does it begin like an array" is not a sufficient test --
    /// the character after the bracket has to be array-ish too.
    static func looksLikeJSONBody(_ data: Data) -> Bool {
        // String(decoding:as:) NEVER fails -- it substitutes U+FFFD for invalid
        // sequences. String(data:encoding:.utf8) returns nil instead, and a
        // 512-byte prefix routinely cuts a multi-byte character in half on a
        // library full of accented titles. That nil was read as "not JSON" and
        // threw on a perfectly good response, which broke VOD loading on a real
        // provider (2026-08-11). Only the FIRST character matters here, so a
        // replacement char at the truncated tail is harmless.
        // Strip a UTF-8 BOM before looking at the first character.
        // `.whitespacesAndNewlines` does NOT cover U+FEFF, and PHP panels
        // emitting BOM'd JSON are a real thing, JSONSerialization decodes
        // them fine, so this check must not reject them.
        let head = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard !head.isEmpty else { return false }
        switch head.first {
        case "{": return true
        case "f": return head.hasPrefix("false")
        case "n": return head.hasPrefix("null")
        case "[":
            let rest = head.dropFirst().drop { $0.isWhitespace }
            guard let c = rest.first else { return true }   // "[" then EOF: truncated array
            return c == "{" || c == "]" || c == "\"" || c.isNumber
        default: return false
        }
    }

    /// Throws when the body is not JSON, carrying what the server actually
    /// said so the user sees the real reason instead of an empty library.
    static func requireJSONBody(_ data: Data, action: String) throws {
        guard !looksLikeJSONBody(data) else { return }
        // Same lenient decode as above: this only ever feeds an error message,
        // so a truncated multi-byte tail must not turn it into an empty string.
        let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw NSError(
            domain: "AerioXtream", code: 2,
            userInfo: [NSLocalizedDescriptionKey:
                snippet.isEmpty
                    ? "The server returned an empty response for \(action)."
                    : "The server returned an error for \(action): \(snippet)"]
        )
    }

    // MARK: - VOD Stream URL
    func vodStreamURL(for vod: XtreamVODItem) -> URL? {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let ext = vod.containerExtension.isEmpty ? "mp4" : vod.containerExtension
        return URL(string: "\(base)/movie/\(username)/\(password)/\(vod.streamID).\(ext)")
    }


    // MARK: - Series Categories
    func getSeriesCategories() async throws -> [XtreamCategory] {
        let url = try buildURL(path: "/player_api.php", params: ["action": "get_series_categories"])
        let (data, response) = try await loggedData(from: url)
        try validate(response: response)
        try Self.requireJSONBody(data, action: "categories")
        // Some panels return false/null/object for missing categories, treat as empty
        return (try? decode([XtreamCategory].self, from: data)) ?? []
    }

    // MARK: - Series
    func getSeries(categoryID: String? = nil) async throws -> [XtreamSeriesItem] {
        var params: [String: String] = ["action": "get_series"]
        if let id = categoryID { params["category_id"] = id }
        let url = try buildURL(path: "/player_api.php", params: params)
        // A full series library runs to tens of MB. Stream it to a temp file
        // and decode from a memory-mapped read so the whole body is never
        // resident in RAM at once (Android GH #26/#31 parity). v1.6.10:
        // HTTPRouter so HSTS-preloaded TLD HTTP URLs work.
        let (tempURL, response) = try await HTTPRouter.download(from: url, using: Self.largeLibrarySession)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try validate(response: response)
        let data = try Data(contentsOf: tempURL, options: .mappedIfSafe)
        try Self.requireJSONBody(data, action: "the series library")
        // Some panels return false/null/object for empty or unavailable series, treat as empty
        if let items = try? decode([XtreamSeriesItem].self, from: data) { return items }
        DebugLogger.shared.log("XC get_series: non-array response (\(data.count) bytes), treating as empty",
                               category: "VOD", level: .warning)
        return []
    }

    // MARK: - EPG (short)

    /// Per-host governor for the per-stream EPG endpoint.
    ///
    /// This endpoint is the single most dangerous call in the app: it is
    /// inherently one-request-per-channel, and on a 14k-channel panel any
    /// caller that loops over channels becomes a flood. Measured on crx.watch
    /// 2026-08-11: 14,264 calls in one session, which tripped the provider's
    /// Cloudflare bot protection and got the user's IP banned outright.
    ///
    /// Bounding the CALLERS was tried first and was the wrong altitude -- a
    /// cap plus circuit breaker went into the guide's fallback, and the very
    /// next measurement showed 2,258 calls in a single minute from the OTHER
    /// call sites (ChannelListView, HomeView, and a second site in the guide
    /// itself). There are five callers today and nothing stops a sixth. So the
    /// budget lives here, at the chokepoint every caller must pass through:
    /// bound it once and every present and future caller is bounded with it.
    ///
    /// Deliberately per-HOST, not per-server-record: two playlists pointed at
    /// the same provider share one provider's patience.
    actor ShortEPGGovernor {
        static let shared = ShortEPGGovernor()

        /// Calls allowed per host per window. 400 comfortably covers a guide
        /// screen's worth of visible rows; it does not cover a library walk.
        private let budget = 400
        private let window: TimeInterval = 600      // 10 minutes
        private let failuresToOpen = 8
        private let openDuration: TimeInterval = 900 // 15 minutes

        private var used: [String: Int] = [:]
        private var windowStart: [String: Date] = [:]
        private var consecutiveFailures: [String: Int] = [:]
        private var openUntil: [String: Date] = [:]

        /// Returns false when this call must NOT go out.
        func allow(host: String, now: Date = Date()) -> Bool {
            if let until = openUntil[host] {
                if now < until { return false }
                openUntil[host] = nil
                consecutiveFailures[host] = 0
            }
            let start = windowStart[host] ?? now
            if now.timeIntervalSince(start) > window {
                windowStart[host] = now
                used[host] = 0
            } else if windowStart[host] == nil {
                windowStart[host] = now
            }
            let count = used[host] ?? 0
            guard count < budget else { return false }
            used[host] = count + 1
            return true
        }

        func recordSuccess(host: String) { consecutiveFailures[host] = 0 }

        func recordFailure(host: String, now: Date = Date()) {
            let n = (consecutiveFailures[host] ?? 0) + 1
            consecutiveFailures[host] = n
            if n >= failuresToOpen, openUntil[host] == nil {
                openUntil[host] = now.addingTimeInterval(openDuration)
                DebugLogger.shared.log(
                    "Short-EPG governor OPENED for \(host) after \(n) consecutive failures; "
                    + "no further get_short_epg calls to this host for \(Int(openDuration / 60))m. "
                    + "Continuing would deepen a rate-limit or ban.",
                    category: "EPG", level: .warning)
            }
        }
    }

    /// Thrown when the governor above is refusing calls. Callers already treat
    /// a throw as "no EPG for this channel", so this needs no call-site changes.
    struct ShortEPGThrottled: Error {}

    func getEPG(streamID: String, limit: Int = 3) async throws -> XtreamEPGResponse {
        let url = try buildURL(path: "/player_api.php", params: [
            "action": "get_short_epg",
            "stream_id": streamID,
            "limit": String(limit)
        ])
        let host = url.host ?? baseURL
        guard await ShortEPGGovernor.shared.allow(host: host) else {
            throw ShortEPGThrottled()
        }
        do {
            let (data, response) = try await loggedData(from: url)
            try validate(response: response)
            let decoded = try decode(XtreamEPGResponse.self, from: data)
            await ShortEPGGovernor.shared.recordSuccess(host: host)
            return decoded
        } catch {
            // Cancellation is the DEVICE giving up (a scrolled-away cell's
            // 15s race, a torn-down view), not the provider refusing. Counting
            // it opened the 15-minute host breaker on slow-but-honest links,
            // eight 14-second answers in a row read as eight "failures" and
            // silenced short-EPG for the whole host.
            let isDeviceSideCancel = error is CancellationError
                || (error as? URLError)?.code == .cancelled
            if !isDeviceSideCancel {
                await ShortEPGGovernor.shared.recordFailure(host: host)
            }
            throw error
        }
    }

    // MARK: - M3U Playlist (contains real proxy stream URLs)
    // Dispatcharr and most Xtream panels serve the actual playable URLs in the M3U,
    // not in the /live/user/pass/id.ext format from the JSON API.
    // The M3U embeds URLs like /proxy/ts/stream/{uuid} for Dispatcharr.
    /// NOTE: currently has no callers - Apple loads XC live channels from
    /// `getLiveStreams()` (player_api.php JSON), which is why the Android-only
    /// get.php 404 below never affected iOS/tvOS. Kept (and kept correct) so a
    /// future M3U-based parity path can't inherit the bug.
    ///
    /// `output` is required by some panels: crx.watch returns a bare HTTP 404
    /// for `type=m3u_plus` with no `output`, and 200 for `output=ts`. Android
    /// omitted it and could not add that provider's playlist at all.
    /// Xtream credentials recovered from a pasted `get.php` playlist URL.
    ///
    /// Providers hand out links like
    /// `http://host:8080/get.php?username=U&password=P&type=m3u_plus&output=ts`,
    /// and users reasonably paste them as an "M3U URL" playlist rather than
    /// picking the Xtream Codes type. That lands them on the worst path we
    /// have: the panel flattens live + ALL VOD + ALL series into one file
    /// (538MB on a provider measured 2026-08-10) and frequently emits
    /// `tvg-id=""` on every entry, so the guide can never match. The XC JSON
    /// behind the SAME credentials is 23.7MB and carries epg_channel_id.
    ///
    /// Returns nil for anything that is not unambiguously an XC get.php URL
    /// carrying both credentials.
    static func credentials(fromGetPhpURL raw: String)
        -> (base: String, username: String, password: String)? {
        guard raw.range(of: "get.php", options: .caseInsensitive) != nil,
              let comps = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host,
              let items = comps.queryItems else { return nil }
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value
        }
        guard let user = value("username"), !user.isEmpty,
              let pass = value("password") else { return nil }
        // Everything before the trailing "/get.php" is the panel base, so
        // panels served from a subdirectory keep working.
        var basePath = comps.path
        if let r = basePath.range(of: "/get.php", options: [.caseInsensitive, .backwards]) {
            basePath = String(basePath[..<r.lowerBound])
        }
        let port = comps.port.map { ":\($0)" } ?? ""
        return ("\(scheme)://\(host)\(port)\(basePath)", user, pass)
    }

    /// The XMLTV feed for a panel recovered by [credentials(fromGetPhpURL:)].
    static func derivedXMLTVURL(fromGetPhpURL raw: String) -> String? {
        guard let xc = credentials(fromGetPhpURL: raw),
              var comps = URLComponents(string: "\(xc.base)/xmltv.php") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "username", value: xc.username),
            URLQueryItem(name: "password", value: xc.password),
        ]
        return comps.url?.absoluteString
    }

    func m3uURL() -> URL? {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return URL(string: "\(base)/get.php?username=\(username)&password=\(password)&type=m3u_plus&output=ts")
    }

    /// Standard Xtream Codes bulk XMLTV EPG feed, the full guide every
    /// other XC client consumes. The server renders programme names its
    /// own way here (dummy-EPG name settings, `<category>` tags, etc.),
    /// unlike the per-stream `get_short_epg` JSON. Routed through
    /// `buildURL` so username/password are query-encoded.
    func xmltvURL() -> URL? {
        try? buildURL(path: "/xmltv.php", params: [:])
    }

    // Removed the unused `fetchM3UStreamURLs()` (2026-07-13): it had zero
    // callers and was the one XC path that buffered the whole m3u_plus body
    // into a String before parsing (the Android GH #31 shape). The live-channel
    // list is served by `getLiveStreams()` (JSON); the raw m3u_plus is only
    // parsed via the streaming `M3UParser.fetchAndParse` disk path.

    /// Build ordered stream URL attempts for a channel.
    /// Xtream standard: /live/user/pass/stream_id.ext
    /// .ts first on BOTH platforms (GH #59 perf: 3-4s XC tunes vs near-instant
    /// Direct Connect). The old tvOS .m3u8-first order dated from the
    /// AVPlayer-only era: classifyStreamURL trusts the extension, so the .m3u8
    /// URL locked the AVPlayer-direct-HLS engine with NO probe - but
    /// Dispatcharr's XC endpoint serves raw MPEG-TS for .m3u8 requests, and
    /// every tvOS tune burned the ~4s AVPlayer stall watchdog before falling
    /// back to mpv. The .ts URL classifies .mpegTS, hits the cached per-host
    /// probe, and routes straight to mpv - Direct Connect speed. Genuine-HLS
    /// panels still play via the .m3u8 fallback in the retry ladder.
    /// Note: requires Dispatcharr stream profile set to "Redirect" to work correctly.
    func streamURLs(for stream: XtreamStream) -> [URL] {
        var urls: [URL] = []
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        if let url = URL(string: "\(base)/live/\(username)/\(password)/\(stream.streamID).ts") {
            urls.append(url)
        }
        if let url = URL(string: "\(base)/live/\(username)/\(password)/\(stream.streamID).m3u8") {
            urls.append(url)
        }
        // direct_source field if server provides it
        if let direct = stream.directSource, !direct.isEmpty, let url = URL(string: direct) {
            urls.append(url)
        }
        return urls
    }

    // MARK: - Helpers

    /// Wraps the data fetch with DebugLogger timing and result logging.
    /// v1.6.10: routed through `HTTPRouter` so plain-HTTP requests against
    /// HSTS-preloaded TLDs (`.app`, `.dev`, etc.) bypass URLSession's
    /// HSTS layer via Network.framework. URLSession remains the path for
    /// HTTPS, IP literals, and non-preloaded TLDs.
    private func loggedData(from url: URL) async throws -> (Data, URLResponse) {
        let start = Date()
        do {
            let result = try await HTTPRouter.data(from: url, using: session)
            let status   = (result.1 as? HTTPURLResponse)?.statusCode
            let duration = Date().timeIntervalSince(start)
            // v1.6.8 (Codex D4): the manual `replacingOccurrences`
            // redaction that used to live here was fragile, it
            // missed percent-encoded passwords and leaked the
            // username regardless. `logNetwork` already routes
            // through `DebugLogger.sanitize()` which handles the
            // Xtream query-param pattern (`?username=X&password=Y`)
            // uniformly, so we hand the raw URL to the logger and
            // let the centralised sanitizer do the work.
            DebugLogger.shared.logNetwork(method: "GET", url: url.absoluteString, statusCode: status,
                                          duration: duration, bytesReceived: result.0.count)
            return result
        } catch {
            let duration = Date().timeIntervalSince(start)
            DebugLogger.shared.logNetwork(method: "GET", url: url.absoluteString,
                                          duration: duration, error: error)
            throw error
        }
    }

    private func buildURL(path: String, params: [String: String]) throws -> URL {
        guard var components = URLComponents(string: baseURL + path) else {
            throw APIError.invalidURL
        }
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "username", value: username),
            URLQueryItem(name: "password", value: password)
        ]
        queryItems += params.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.queryItems = queryItems
        guard let url = components.url else { throw APIError.invalidURL }
        return url
    }

    private func validate(response: URLResponse) throws {
        try validate(response: response, data: nil)
    }

    /// Body-aware validation. When `data` is provided we also detect the common
    /// "user typed a Dispatcharr/reverse-proxy URL by mistake" case: the server
    /// returns HTTP 200 with an HTML login page, which would otherwise fall
    /// through to JSON decoding and produce a wall-of-HTML error.
    private func validate(response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        switch http.statusCode {
        case 200...299: break
        case 401: throw APIError.unauthorized
        case 403:
            // Surface the server's own words. Providers put the real reason in
            // a short text/plain body ("banned for repeated abuse", "max
            // connections reached"); paraphrasing it helps nobody, and
            // asserting a cause we have not verified is how a Cloudflare ban
            // got reported as a missing Dispatcharr API key.
            var reason: String? = nil
            if let data, !data.isEmpty,
               let body = String(data: data.prefix(200), encoding: .utf8)?
                   .trimmingCharacters(in: .whitespacesAndNewlines),
               !body.isEmpty, !body.hasPrefix("<") {
                reason = String(body.prefix(160))
            }
            throw APIError.forbidden(reason)
        default: throw APIError.serverError(http.statusCode)
        }

        // HTML-sniffing: Content-Type header OR first few bytes of the body.
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let bodyLooksHTML: Bool = {
            guard let data, data.count > 0 else { return false }
            let prefix = data.prefix(64)
            guard let head = String(data: prefix, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
            return head.hasPrefix("<!doctype html") || head.hasPrefix("<html") || head.hasPrefix("<head")
        }()
        if contentType.contains("text/html") || bodyLooksHTML {
            // Show only scheme://host:port/path (no query, no userinfo) in this
            // user-facing message. The Xtream endpoint carries username and
            // password in the query string, and this error text can be
            // screenshotted or pasted into a bug report; host+path is what the
            // user needs to verify the endpoint (the common mistake is a wrong
            // port or path, not the credentials).
            let safeURL: String = {
                guard let u = http.url,
                      var comps = URLComponents(url: u, resolvingAgainstBaseURL: false)
                else { return "the URL" }
                comps.query = nil
                comps.fragment = nil
                comps.user = nil
                comps.password = nil
                return comps.string ?? "the URL"
            }()
            throw APIError.decodingError(NSError(
                domain: "XtreamCodesAPI",
                code: -10,
                userInfo: [NSLocalizedDescriptionKey:
                    "The server returned a web page instead of Xtream Codes API data. Double-check the Server URL. It should point to the Xtream-compatible endpoint (often a different port than the web admin). Verify by opening \(safeURL) in a browser: you should see JSON, not a login page."
                ]
            ))
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try Self.jsonDecoder.decode(type, from: data)
        } catch {
            throw APIError.decodingError(error)
        }
    }

    private func decodeDispatcharrServerInfo(from data: Data) throws -> DispatcharrServerInfo {
        let decoder = Self.jsonDecoder

        // Most common: { "version": "...", ... }
        if let direct = try? decoder.decode(DispatcharrServerInfo.self, from: data) {
            return direct
        }

        // Some deployments wrap responses: { "data": { ... } }
        struct Wrapper: Decodable { let data: DispatcharrServerInfo }
        if let wrapped = try? decoder.decode(Wrapper.self, from: data) {
            return wrapped.data
        }

        // Last resort: surface the body for debugging.
        let body = String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
        throw APIError.decodingError(NSError(
            domain: "DispatcharrAPI",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "Unrecognized /api/version/ response. Body: \(String(body.prefix(800)))"]
        ))
    }
}

// MARK: - Xtream Response Models
struct XtreamAccountInfo: Decodable {
    struct UserInfo: Decodable {
        let username: String
        let status: String
        let expDate: String?
        let maxConnections: String?
        let activeConnections: String?

        enum CodingKeys: String, CodingKey {
            case username, status
            case expDate = "exp_date"
            case maxConnections = "max_connections"
            case activeConnections = "active_connections"
        }
    }
    /// Catch-up (timeshift): the panel's server_info block. `timezone` is
    /// the zone the panel renders EPG times AND parses the timeshift URL's
    /// `start` segment in -- sending UTC to a non-UTC panel plays the wrong
    /// hour (the classic XC catch-up footgun).
    struct ServerInfo: Decodable {
        let timezone: String?
        enum CodingKeys: String, CodingKey { case timezone }
    }
    let userInfo: UserInfo
    let serverInfo: ServerInfo?
    enum CodingKeys: String, CodingKey {
        case userInfo = "user_info"
        case serverInfo = "server_info"
    }
}

struct XtreamCategory: Decodable, Identifiable {
    let id: String
    let name: String
    let parentID: Int?

    enum CodingKeys: String, CodingKey {
        case id = "category_id"
        case name = "category_name"
        case parentID = "parent_id"
    }
}

struct XtreamStream: Decodable, Identifiable {
    let id: Int
    let streamID: Int
    let name: String
    let streamIcon: String?
    let epgChannelID: String?
    let added: String?
    let categoryID: String?
    /// GH #59: the panel's channel number, preserved VERBATIM as a string.
    /// Subchannels are decimal ("6.1", "18.2"); the old `num: Int?` decode
    /// nil'ed every one of them and the list-index fallback then hid the
    /// fact - same class of bug the M3U path fixed in d1ac87a.
    let channelNumber: String?
    let allowedOutputFormats: [String]?  // e.g. ["ts"], ["ts","m3u8"]
    let directSource: String?            // sometimes set to a direct HLS URL
    /// Catch-up: 1 when the provider archives this channel. Real panels
    /// send Int OR String ("1"), so this is parsed loosely in init.
    let tvArchive: Int
    /// Catch-up retention window in DAYS (mixed String/Int upstream).
    let tvArchiveDuration: Int
    /// `stream_type == "radio_streams"` (Dispatcharr's XC output and
    /// classic panels mark radio this way).
    let isRadio: Bool

    enum CodingKeys: String, CodingKey {
        case streamType = "stream_type"
        case streamID = "stream_id"
        case name
        case streamIcon = "stream_icon"
        case epgChannelID = "epg_channel_id"
        case added
        case categoryID = "category_id"
        case num
        case allowedOutputFormats = "allowed_output_formats"
        case directSource = "direct_source"
        case tvArchive = "tv_archive"
        case tvArchiveDuration = "tv_archive_duration"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // stream_id and name can arrive as different types or be absent on malformed entries.
        if let intID = try? c.decode(Int.self, forKey: .streamID) {
            streamID = intID
        } else if let strID = try? c.decode(String.self, forKey: .streamID), let parsed = Int(strID) {
            streamID = parsed
        } else {
            streamID = 0
        }
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        streamIcon = try? c.decode(String.self, forKey: .streamIcon)
        epgChannelID = try? c.decode(String.self, forKey: .epgChannelID)
        added = try? c.decode(String.self, forKey: .added)
        categoryID = try? c.decode(String.self, forKey: .categoryID)
        // GH #59: tolerant `num` ladder (Double flattening whole numbers,
        // then Int, then trimmed String) so decimal subchannel numbers
        // survive. Panels send all three shapes.
        if let d = try? c.decode(Double.self, forKey: .num) {
            channelNumber = d == d.rounded() ? String(Int(d)) : String(d)
        } else if let i = try? c.decode(Int.self, forKey: .num) {
            channelNumber = String(i)
        } else if let s = try? c.decode(String.self, forKey: .num) {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            channelNumber = trimmed.isEmpty ? nil : trimmed
        } else {
            channelNumber = nil
        }
        allowedOutputFormats = try? c.decode([String].self, forKey: .allowedOutputFormats)
        directSource = try? c.decode(String.self, forKey: .directSource)
        if let i = try? c.decode(Int.self, forKey: .tvArchive) {
            tvArchive = i
        } else if let str = try? c.decode(String.self, forKey: .tvArchive) {
            tvArchive = Int(str) ?? 0
        } else {
            tvArchive = 0
        }
        if let i = try? c.decode(Int.self, forKey: .tvArchiveDuration) {
            tvArchiveDuration = i
        } else if let str = try? c.decode(String.self, forKey: .tvArchiveDuration) {
            tvArchiveDuration = Int(str) ?? 0
        } else {
            tvArchiveDuration = 0
        }
        isRadio = ((try? c.decode(String.self, forKey: .streamType)) ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased() == "radio_streams"
        // GH #59: identity is the panel's stream_id, never the channel
        // number - the old `num ?? streamID` mixed two ID spaces and could
        // collide Identifiable rows.
        id = streamID
    }


    /// Best format for iOS: always m3u8 (HLS), AVPlayer handles it natively.
    var bestFormat: String { "m3u8" }
}

struct XtreamEPGResponse: Decodable {
    let epgListings: [XtreamEPGItem]
    enum CodingKeys: String, CodingKey { case epgListings = "epg_listings" }
}

struct XtreamEPGItem: Decodable {
    let title: String
    let description: String
    let start: String
    let end: String
    let channelID: String

    enum CodingKeys: String, CodingKey {
        case title, description, start, end
        case channelID = "channel_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // XC protocol Base64-encodes title and description in get_short_epg responses.
        let rawTitle = (try? c.decode(String.self, forKey: .title)) ?? ""
        let rawDesc  = (try? c.decode(String.self, forKey: .description)) ?? ""
        title       = Self.decodeBase64(rawTitle)
        description = Self.decodeBase64(rawDesc)
        start       = (try? c.decode(String.self, forKey: .start)) ?? ""
        end         = (try? c.decode(String.self, forKey: .end)) ?? ""
        channelID   = (try? c.decode(String.self, forKey: .channelID)) ?? ""
    }

    private static func decodeBase64(_ value: String) -> String {
        guard let data = Data(base64Encoded: value, options: .ignoreUnknownCharacters),
              let decoded = String(data: data, encoding: .utf8) else { return value }
        return decoded
    }
}


// MARK: - Xtream VOD Item
struct XtreamVODItem: Decodable, Identifiable {
    let id: Int
    let streamID: Int
    let name: String
    let streamIcon: String?
    let categoryID: String?
    let containerExtension: String
    let rating: String?
    let plot: String?
    let cast: String?
    let director: String?
    let genre: String?
    let releaseDate: String?
    let youtubeTrailer: String?
    /// Movies tab (2026-09): provider add time, unix seconds as a string
    /// on every panel seen so far. Drives Recently Added; nil when absent.
    let added: String?

    enum CodingKeys: String, CodingKey {
        case streamID = "stream_id"
        case name
        case streamIcon = "stream_icon"
        case categoryID = "category_id"
        case containerExtension = "container_extension"
        case rating
        case plot
        case cast
        case director
        case genre
        case releaseDate = "releasedate"
        case youtubeTrailer = "youtube_trailer"
        case added
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // stream_id can arrive as Int or String depending on the provider.
        if let intID = try? c.decode(Int.self, forKey: .streamID) {
            streamID = intID
        } else if let strID = try? c.decode(String.self, forKey: .streamID), let parsed = Int(strID) {
            streamID = parsed
        } else {
            streamID = 0
        }
        // name can be missing or null on malformed entries; default to empty string so the
        // item is still included rather than blowing up the entire response decode.
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        streamIcon = try? c.decode(String.self, forKey: .streamIcon)
        categoryID = try? c.decode(String.self, forKey: .categoryID)
        containerExtension = (try? c.decode(String.self, forKey: .containerExtension)) ?? "mp4"
        rating = try? c.decode(String.self, forKey: .rating)
        plot = try? c.decode(String.self, forKey: .plot)
        // v0.26.0: tolerate array-shaped cast/director (joined).
        cast = c.decodeFlexibleString(forKey: .cast)
        director = c.decodeFlexibleString(forKey: .director)
        genre = try? c.decode(String.self, forKey: .genre)
        releaseDate = try? c.decode(String.self, forKey: .releaseDate)
        youtubeTrailer = try? c.decode(String.self, forKey: .youtubeTrailer)
        if let s = try? c.decode(String.self, forKey: .added) {
            added = s
        } else if let n = try? c.decode(Int.self, forKey: .added) {
            added = String(n)
        } else {
            added = nil
        }
        id = streamID
    }
}


// MARK: - Flexible string decoding (Dispatcharr v0.26.0)

extension KeyedDecodingContainer {
    /// Decode a field a provider may send as EITHER a JSON string
    /// ("Actor A, Actor B") OR a JSON array (["Actor A", "Actor B"]).
    /// Dispatcharr v0.26.0 began returning cast / actors / director as
    /// full lists (the "no longer truncated to first name" fix, #1228).
    /// A plain `decode(String.self)` throws on the array shape, so the
    /// value would silently vanish from the UI; this joins arrays with
    /// ", " to match the single-string display the app already renders.
    /// Returns nil when the key is absent, null, or resolves to empty.
    func decodeFlexibleString(forKey key: Key) -> String? {
        if let s = try? decode(String.self, forKey: key) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let arr = try? decode([String].self, forKey: key) {
            let joined = arr
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    /// Decode a value Dispatcharr/DRF may serialize as EITHER a JSON
    /// number or a JSON string, returning it as a String. Returns nil for
    /// missing / null / empty. Used by `DispatcharrStream.StreamStats`
    /// numeric fields (`source_fps`, `ffmpeg_output_bitrate`), which arrive
    /// inconsistently typed, the same DRF quirk that forced
    /// `DispatcharrChannel.channelNumber` to a tolerant decode. Tries
    /// String first (covers "1080", "59.94"), then Double (drops a
    /// trailing .0 for whole numbers), then Int.
    func decodeStringOrNumber(forKey key: Key) -> String? {
        if let s = try? decode(String.self, forKey: key) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let d = try? decode(Double.self, forKey: key) {
            return d == d.rounded() ? String(Int(d)) : String(d)
        }
        if let i = try? decode(Int.self, forKey: key) {
            return String(i)
        }
        return nil
    }
}

// MARK: - Xtream Series Item
struct XtreamSeriesItem: Decodable, Identifiable {
    let id: Int
    let seriesID: Int
    let name: String
    let cover: String?
    let plot: String?
    let cast: String?
    let director: String?
    let genre: String?
    let releaseDate: String?
    let rating: String?
    let categoryID: String?

    enum CodingKeys: String, CodingKey {
        case seriesID = "series_id"
        case name
        case cover
        case plot
        case cast
        case director
        case genre
        case releaseDate = "releaseDate"
        case rating
        case categoryID = "category_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // series_id can arrive as Int or String depending on the provider.
        if let intID = try? c.decode(Int.self, forKey: .seriesID) {
            seriesID = intID
        } else if let strID = try? c.decode(String.self, forKey: .seriesID), let parsed = Int(strID) {
            seriesID = parsed
        } else {
            seriesID = 0
        }
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        cover = try? c.decode(String.self, forKey: .cover)
        plot = try? c.decode(String.self, forKey: .plot)
        // v0.26.0: tolerate array-shaped cast/director (joined).
        cast = c.decodeFlexibleString(forKey: .cast)
        director = c.decodeFlexibleString(forKey: .director)
        genre = try? c.decode(String.self, forKey: .genre)
        releaseDate = try? c.decode(String.self, forKey: .releaseDate)
        rating = try? c.decode(String.self, forKey: .rating)
        categoryID = try? c.decode(String.self, forKey: .categoryID)
        id = seriesID
    }
}

// Cast audio, 2026-09-13: the `DispatcharrOutputProfile` row model, its
// stereo-AAC pick and the `?output_profile=<id>` URL helpers that used to
// live here are GONE. A cast session ingests the plain stream URL and the
// proxy's demuxed audio rendition hands AC-3 / E-AC-3 straight to a
// receiver whose MSE measured audio/mp4 support for it, so nothing
// server-side is ever requested and the phone transcodes nothing.

// MARK: - Dispatcharr Native API
struct DispatcharrAPI {
    /// The same-server check or a held profile's sign-in form: may reach a held playlist's address.
    var heldCheck = false
    enum Auth {
        /// Bearer-with-API-key, the "bearer" shape inside
        /// `DispatcharrAuthHeaderMode.bearer`. Sends
        /// `Authorization: Bearer <api-key>`. Auth value is fixed
        /// for the lifetime of the API instance.
        case bearer(String)
        /// X-API-Key (or `ApiKey ...`, per `authMode`). Auth value
        /// is fixed for the lifetime of the API instance.
        case apiKey(String)
        /// v1.7 Direct Connect, looks up a live JWT access token
        /// from `DispatcharrTokenStore.shared` keyed by server ID at
        /// every request. Tokens are short-lived (30 min access, 24h
        /// refresh) and rotate as they expire, which is why the API
        /// instance can't hold the value directly. Retry-on-401 with
        /// silent refresh is wired in `dataWithJWTRetry`.
        case jwtSession(serverID: UUID)
    }

    let baseURL: String
    let auth: Auth
    /// User-Agent string sent on every request. Dispatcharr reads this from
    /// the standard HTTP header and surfaces it in the admin Stats panel
    /// so users can identify which device is connected. Callers with a
    /// `ServerConnection` should pass `server.effectiveUserAgent` here;
    /// legacy callsites that don't have a server reference fall back to
    /// the app-wide default.
    let userAgent: String
    /// v1.6.20: per-server auth header shape, persisted on the
    /// `ServerConnection` after Test Connection auto-detects what the
    /// server accepts. Default `.xapikey` matches v1.6.16+ behavior
    /// (preferred, full VOD episode visibility); `verifyConnection`
    /// auto-falls-back to `.both` then `.bearer` on HTTP 401 so users
    /// on Dispatcharr builds that reject X-API-Key alone get connected
    /// without intervention. Bearer auth (`auth == .bearer`) ignores
    /// this field, that path is unambiguous.
    let authMode: DispatcharrAuthHeaderMode

    /// v1.7.x: identifies which `ServerConnection` this API instance
    /// belongs to, so `dataWithJWTRetry` can drive the silent api_key
    /// re-bootstrap path (Save Credentials Option 1). Optional because
    /// static helpers like `login()` and `refreshAccessToken()` don't
    /// have a server context, and pre-v1.7.x call sites that pass auth
    /// directly from a primitive api_key string keep working unchanged.
    let serverID: UUID?

    /// v1.7.x: saved Dispatcharr admin username for silent re-auth
    /// when the api_key 401s. Sourced from `ServerConnection.username`
    /// at construction time. Only populated for `.apiKey` instances
    /// whose owning server is in Username & Password mode (saved
    /// credentials present); empty / nil for API-Key-only servers
    /// disables the silent rebootstrap path so we never call
    /// `/api/accounts/token/` against a server whose user never
    /// agreed to credential-based auth.
    let savedUsername: String?

    init(baseURL: String,
         auth: Auth,
         userAgent: String = DeviceInfo.defaultUserAgent,
         authMode: DispatcharrAuthHeaderMode = .xapikey,
         serverID: UUID? = nil,
         savedUsername: String? = nil) {
        self.baseURL = baseURL
        self.auth = auth
        self.userAgent = userAgent
        self.authMode = authMode
        self.serverID = serverID
        self.savedUsername = savedUsername
    }


    // Shared session, reused across all calls (avoid creating a new URLSession per request).
    // 20s per-request idle timeout mirrors XtreamCodesAPI's session: lets
    // error states (dead container, firewalled host, etc.) surface well
    // inside the 20s mark instead of the 60s Apple default that makes the
    // app feel "perpetually loading" to a user whose server is actually
    // down. Resource-wide 300s still covers large EPG/VOD payloads.
    //
    // v1.6.20: a `RedirectPreservingDelegate` is wired here so a same-host
    // redirect (a reverse proxy that 301s `/api` → `/api/`) keeps the
    // sign-in: URLSession drops `Authorization` on every hop by itself, and
    // the follow-up request then lands at the auth wall and 401s while the
    // user blames the API key. URLSession also re-sends `X-API-Key` to any
    // other host (measured 2026-11-13), so the delegate runs
    // RedirectAuthPolicy: sign-in copied back on a hop to the same host and
    // port, removed on another host or port or from https to http.
    private static let redirectDelegate = RedirectPreservingDelegate()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        // v1.6.21: bumped from 20s/300s to 60s/600s. Real-world
        // probing of a self-hosted Dispatcharr 0.23.0 with a large
        // library showed `/api/epg/grid/` returning 24.3 MB JSON in
        // 30.6 seconds (single bulk fetch). The previous 20s
        // per-request timeout cut that off mid-stream, surfacing as
        // "Bulk EPG failed: cannot parse response, falling back
        // to lazy loading" in user logs. 60s comfortably covers
        // the EPG grid plus headroom for slower deployments;
        // 600s resource-wide handles the rare case where mpv-
        // adjacent endpoints stream multi-MB payloads. Combined
        // with the 4-concurrent gate above, this doesn't risk
        // amplifying load: slower requests still queue politely
        // through the semaphore.
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config,
                          delegate: redirectDelegate,
                          delegateQueue: nil)
    }()
    private static let bulkEPGSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config,
                          delegate: redirectDelegate,
                          delegateQueue: nil)
    }()
    private var session: URLSession { Self.session }

    /// Reusable decoder. v1.6.22: previously every decode site
    /// (~18 in this class) constructed a fresh `JSONDecoder()`,
    /// which is wasteful on the initial-sync hot path. JSONDecoder
    /// is thread-safe for concurrent `decode(...)` calls so a
    /// single static instance is fine. No custom strategies are
    /// configured anywhere in DispatcharrAPI (key strategies and
    /// date strategies are explicit per-model via CodingKeys +
    /// per-field type juggling), so a default decoder suffices.
    private static let jsonDecoder = JSONDecoder()
    private var decoder: JSONDecoder { Self.jsonDecoder }

    /// Headers for the current `authMode`. All other DispatcharrAPI
    /// methods read this, only `verifyConnection` overrides it during
    /// auth-shape discovery (see `headers(for:)`).
    private var headers: [String: String] { headers(for: authMode) }

    /// Auth + UA headers only, no JSON content negotiation.
    ///
    /// Use this when calling Dispatcharr endpoints that don't return
    /// JSON, notably `/output/epg` (XMLTV stream). Locked-down
    /// deployments require the same X-API-Key / Authorization that
    /// `/api/*` does, but adding `Accept: application/json` to a
    /// non-JSON endpoint can trip content-type middleware on some
    /// builds. Stripped here to keep the request minimal.
    /// v1.6.22: Freyguy1975's Synology setup returned 403 on the
    /// XMLTV stream until headers were attached.
    var streamAuthHeaders: [String: String] {
        var h = headers
        h.removeValue(forKey: "Content-Type")
        h.removeValue(forKey: "Accept")
        return h
    }

    /// Builds the request header dictionary for an explicit auth mode.
    /// Used by `verifyConnection` to iterate header shapes against a
    /// Dispatcharr instance whose auth requirements aren't yet known
    /// (different builds reject different shapes, see the
    /// `DispatcharrAuthHeaderMode` doc comment for the rationale).
    private func headers(for mode: DispatcharrAuthHeaderMode) -> [String: String] {
        var h: [String: String] = [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": userAgent
        ]
        switch auth {
        case .bearer(let token):
            // Bearer-token auth ignores `mode`, the header shape is
            // unambiguous regardless of which Dispatcharr build we're
            // talking to.
            h["Authorization"] = "Bearer \(token)"
        case .apiKey(let key):
            switch mode {
            case .xapikey:
                // v1.6.16+ default. Preferred when the server accepts
                // it, Dispatcharr's per-series episodes endpoint
                // returns the full episode list under X-API-Key alone,
                // whereas adding `Authorization` can route the request
                // through user-scoped session auth that filters
                // visibility to a subset of m3u_accounts.
                h["X-API-Key"] = key
            case .both:
                // Pre-1.6.16 shape. Some Dispatcharr builds REQUIRE
                // the `Authorization` header and reject X-API-Key
                // alone with HTTP 401, that's the bug three users
                // hit in v1.6.19, regardless of API key validity.
                // This shape gets those deployments connected. Cost:
                // the same VOD-episode filtering that v1.6.16 was
                // chasing may resurface for series whose upstream
                // providers fall outside the session's m3u_accounts
                // view. Acceptable trade, partial VOD beats no
                // connection at all.
                h["Authorization"] = "ApiKey \(key)"
                h["X-API-Key"] = key
            case .bearer:
                // Rare, reserved for token-based deployments that
                // don't speak ApiKey at all.
                h["Authorization"] = "Bearer \(key)"
            }
        case .jwtSession(let serverID):
            // v1.7 Direct Connect, read the current access token from
            // the store. If unset (e.g. cold launch before initial
            // login completes), we still emit Accept + UA so the
            // request shape is otherwise correct; the eventual 401
            // triggers `dataWithJWTRetry` to log in and replay.
            if let access = DispatcharrTokenStore.shared.accessToken(for: serverID) {
                h["Authorization"] = "Bearer \(access)"
            }
        }
        return h
    }

    // MARK: - JWT-aware request wrapper

    /// v1.7.x: drop-in wrapper for `HTTPRouter.data(for:using:)` that
    /// transparently refreshes the JWT access token on HTTP 401 and
    /// retries the request once. No-op for `.apiKey` / `.bearer` auth
    /// modes, those return the original response unchanged. Migrate
    /// hot-path call sites (verifyConnection, getEPGGrid,
    /// enrichCategories, getAllEPGData) to this wrapper so that a
    /// session that's been idle past the 30-min access-token TTL
    /// recovers silently instead of erroring out.
    ///
    /// The retry only fires when:
    ///   1. Auth mode is `.jwtSession`
    ///   2. The response status is exactly 401
    ///   3. A refresh token is cached in the store
    ///   4. The refresh call succeeds
    ///
    /// On any failure of those conditions, the original (401)
    /// response is returned to the caller so existing error
    /// handling stays intact. The token store is cleared on
    /// `.refreshExpired` so the next request goes through the
    /// session-warmup path (re-login from Keychain credentials).
    func dataWithJWTRetry(for request: URLRequest,
                          recoverApiKey: Bool = true,
                          using sessionOverride: URLSession? = nil) async throws -> (Data, URLResponse) {
        let session = sessionOverride ?? self.session
        let (data, response) = try await HTTPRouter.data(for: request, using: session)

        // Fast path: not 401. Return verbatim. Both .jwtSession and
        // .apiKey share the same 401-recovery dispatch table below.
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 401 else {
            return (data, response)
        }

        // A 401 from an address the playlist has left (built before an address
        // change, finished after it): no refresh, probe, re-login, or hold from
        // it, so no token or key the old server issues reaches the playlist and
        // no new one goes to the old address.
        let staleKey: String? = { if case .apiKey(let k) = auth { return k }; return nil }()
        let requestURL = request.url?.absoluteString
        if await DispatcharrKeyBroker.isStaleRoute(url: requestURL, serverID: serverID, key: staleKey) {
            debugLog("[ROUTE] 401 from \(request.url?.host ?? "?"), an address the playlist no longer uses: no recovery there")
            return (data, response)
        }

        switch auth {
        case .jwtSession(let serverID):
            // Need a refresh token to even attempt recovery.
            guard let refreshTok = DispatcharrTokenStore.shared.refreshToken(for: serverID) else {
                return (data, response)
            }

            // Refresh the access token. If the refresh has itself
            // expired (>24h idle), clear the store entry so the next
            // session-warmup tick re-logs in from Keychain credentials,
            // and surface the original 401 to the caller.
            let newAccess: String
            do {
                newAccess = try await Self.refreshAccessToken(
                    baseURL: baseURL,
                    refresh: refreshTok,
                    userAgent: userAgent
                )
            } catch DispatcharrDirectConnectError.refreshExpired {
                DispatcharrTokenStore.shared.clear(serverID: serverID)
                return (data, response)
            } catch {
                return (data, response)
            }
            DispatcharrTokenStore.shared.storeRefreshedAccess(serverID: serverID, access: newAccess)

            // Replay the original request with the refreshed Bearer
            // header. Preserve all other headers (Accept, User-Agent,
            // X-API-Key fallback if present) so we don't lose anything
            // the original call emitted.
            var retry = request
            retry.setValue("Bearer \(newAccess)", forHTTPHeaderField: "Authorization")
            return try await HTTPRouter.data(for: retry, using: session)

        case .apiKey(let builtKey):
            // An explicit key check (verifyConnection) reports its own 401.
            guard recoverApiKey else { return (data, response) }
            // DispatcharrHTTPGate sends a key the silent re-login replaced as
            // its successor, so the 401 is about the key that went out.
            let key = DispatcharrRequestGate.shared.replacementKey(for: builtKey, url: requestURL) ?? builtKey
            // 2026-11-09 (Android fd145f3d parity): is the KEY bad, or did
            // only this endpoint refuse it? One /api/core/version/ probe,
            // stopping at Dispatcharr's "Invalid API key" answer, so a bad
            // key costs the server's failed-key budget two attempts here
            // (this request and the probe), never a sweep of header shapes.
            let probe = try await DispatcharrKeyBroker.probe(after401: self, key: key)
            if case .accepted(let mode) = probe, mode != authMode {
                debugLog("[AUTH] 401 was a header-shape rejection; retrying with mode=\(mode.rawValue)")
                DispatcharrKeyBroker.persistAuthMode(mode, key: key, serverID: serverID)
                var retry = request
                retry.setValue(nil, forHTTPHeaderField: "X-API-Key")
                retry.setValue(nil, forHTTPHeaderField: "Authorization")
                headers(for: mode).forEach { retry.setValue($1, forHTTPHeaderField: $0) }
                return try await HTTPRouter.data(for: retry, using: session)
            }
            // A non-default profile's own key (Android fc04722f): it re-signs in
            // ONLY as that profile, with its own stored password, and the new key
            // goes into that profile only. Never the playlist's password, never
            // the playlist's iCloud key. No own password, or a refused re-login:
            // the profile's key is held (requests and streams stop, it prompts).
            if let who = await MainActor.run(body: { DispatcharrKeyBroker.profileIdentity(forKey: key, serverID: serverID) }) {
                guard case .rejected = probe else { return (data, response) }
                if let newKey = await ProfileManager.shared.reloginProfile(who, rejectedKey: key) {
                    DispatcharrRequestGate.shared.noteKeyReplaced(old: key, new: newKey,
                                                                  routes: await DispatcharrKeyBroker.routes(serverID: UUID(uuidString: who.playlistID)))
                    debugLog("[AUTH] 401 on a profile's key; its own re-login OK for \(who); retrying with the new key")
                    return try await HTTPRouter.data(for: withApiKey(newKey, request), using: session)
                }
                if await MainActor.run(body: { DispatcharrKeyBroker.holdProfileKey(key: key, identity: who) }) {
                    throw DispatcharrGateError.keyRejected
                }
                return (data, response)
            }
            // v1.7.x: silent api_key re-bootstrap. Only fires when:
            //   1. The instance was built with a serverID (production
            //      callers via ServerConnection, static helpers like
            //      login() never have one).
            //   2. The server has a saved username (i.e. it was
            //      onboarded in Username & Password mode and creds
            //      are sitting in Keychain).
            //
            // Both gates need to pass before we attempt re-auth, so
            // pure API-Key-mode users never see a `/api/accounts/token/`
            // call against a server whose user didn't agree to
            // credential-based auth. Surfaces the original 401 on
            // any failure so existing error-handling paths stay
            // intact.
            //
            // 2026-11-10 (Android parity): a request built without a
            // serverID or username (the DVR refresh, guide sweeps) still
            // re-signs in when the key is proven bad and the saved playlist
            // that uses it has a stored password. It used to go straight to
            // the hold, so a rotated key held the playlist and prompted
            // until a relaunch, while Android re-signed in within a second.
            // 2026-11-10: a key proven rejected yields to iCloud's key for
            // the playlist first (no network), before a re-login or the hold.
            if case .rejected = probe,
               let cloudKey = await DispatcharrKeyBroker.adoptCloudKey(replacing: key, serverID: serverID) {
                debugLog("[AUTH] 401 on an API-key call; key rejected, retrying once with iCloud's key")
                return try await HTTPRouter.data(for: withApiKey(cloudKey, request), using: session)
            }
            let ownTarget: (id: UUID, username: String)? = {
                guard let sid = serverID, let u = savedUsername, !u.isEmpty else { return nil }
                return (sid, u)
            }()
            var target = ownTarget
            if target == nil, case .rejected = probe {
                target = await DispatcharrKeyBroker.reloginTarget(key: key, serverID: serverID, savedUsername: savedUsername)
            }
            guard let target else {
                if case .rejected = probe,
                   await DispatcharrKeyBroker.holdIfProven(key: key, serverID: serverID, baseURL: baseURL) {
                    throw DispatcharrGateError.keyRejected
                }
                return (data, response)
            }
            if ownTarget == nil {
                debugLog("[AUTH] 401 on an API-key call; key rejected, attempting silent re-login for \(target.id.uuidString.prefix(8))")
            }
            // The refused key goes along: a key the last re-login issued that
            // passed its check and is refused now is a rotation, so a fresh
            // re-login runs (ReloginBook.claim).
            guard let newKey = await Self.silentRebootstrapApiKey(
                serverID: target.id,
                baseURL: baseURL,
                username: target.username,
                userAgent: userAgent,
                refusedKey: key
            ), newKey != key else {
                // A password playlist whose re-login was itself refused
                // gets the same hold, or the re-login would run again every
                // minute (DispatcharrLoginGate).
                if case .rejected = probe,
                   await DispatcharrKeyBroker.holdIfProven(key: key, serverID: serverID, baseURL: baseURL) {
                    throw DispatcharrGateError.keyRejected
                }
                return (data, response)
            }
            // Requests still carrying the old key go out with the new one
            // (DispatcharrHTTPGate), so nothing else spends a failed attempt;
            // to this playlist's addresses only.
            DispatcharrRequestGate.shared.noteKeyReplaced(old: key, new: newKey,
                                                          routes: await DispatcharrKeyBroker.routes(serverID: target.id))
            if ownTarget == nil {
                debugLog("[AUTH] silent re-login OK for \(target.id.uuidString.prefix(8)); retrying with the new key")
            }
            return try await HTTPRouter.data(for: withApiKey(newKey, request), using: session)

        case .bearer:
            // Fixed-bearer mode (Test Connection / one-shot probe).
            // No persistence to refresh against, surface the 401.
            return (data, response)
        }
    }

    /// `request` with `key` in whichever header shape the server's
    /// auto-detected `authMode` expects. Mirrors `headers(for:)` so the
    /// retry ends up byte-identical to a fresh call after a normal
    /// settings-driven api_key swap.
    private func withApiKey(_ key: String, _ request: URLRequest) -> URLRequest {
        var retry = request
        switch authMode {
        case .xapikey:
            retry.setValue(key, forHTTPHeaderField: "X-API-Key")
        case .both:
            retry.setValue("ApiKey \(key)", forHTTPHeaderField: "Authorization")
            retry.setValue(key, forHTTPHeaderField: "X-API-Key")
        case .bearer:
            retry.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return retry
    }

    // MARK: - Verify
    /// - Parameter keyCheck: an explicit key check (Add Playlist, Edit
    ///   Playlist save, the setup receiver, the launch header-shape probe):
    ///   it runs even for a key the rejected-key gate holds (the user may
    ///   have fixed it on the server) and a pass clears that hold. Playlist
    ///   Detail's Test Connection passes false, so a held key fails locally
    ///   and the held-key re-check makes the one request (Android parity).
    func verifyConnection(keyCheck: Bool = true) async throws -> DispatcharrServerInfo {
        // Dispatcharr doesn't currently document a /api/version endpoint in the changelog,
        // and some deployments return the SPA index.html for unknown routes.
        // So we try a few lightweight endpoints and consider it "verified" if we get JSON back.

        let candidatePaths = [
            "/api/channels/groups/?page_size=1",   // lightweight, just 1 group to prove auth works
            "/api/channels/summary/",              // lightweight summary
            "/api/channels/channels/?page_size=1", // just 1 channel to prove auth works
            "/api/channels/",                      // index document (links), allow as last resort
            "/api/core/version/",                  // v0.23.0+ moved version under /api/core/
            "/api/core/version",
            "/api/version/",                       // legacy path kept for older Dispatcharr builds
            "/api/version"
        ]

        // v1.6.20: iterate over auth header shapes when the configured
        // `authMode` is rejected. Some Dispatcharr builds reject
        // `X-API-Key`-alone (v1.6.16+ default) with HTTP 401 even with
        // a perfectly valid Admin API key, they require the legacy
        // `Authorization: ApiKey <key>` header that pre-1.6.16 sent
        // alongside it. Three users on private deployments hit this
        // in v1.6.19. The fix: try the configured mode first, then
        // fall back to other shapes when 401/403 surfaces, and report
        // the working shape back to the caller so it can be persisted
        // on `ServerConnection.dispatcharrAuthMode` for subsequent
        // requests.
        let candidateModes: [DispatcharrAuthHeaderMode] = {
            switch auth {
            case .bearer:
                // Bearer token auth doesn't have a header-shape choice.
                return [.bearer]
            case .apiKey:
                // Try the configured mode first, then the others, deduplicated.
                var modes: [DispatcharrAuthHeaderMode] = [authMode]
                for m in [DispatcharrAuthHeaderMode.xapikey, .both, .bearer] {
                    if !modes.contains(m) { modes.append(m) }
                }
                return modes
            case .jwtSession:
                // v1.7 Direct Connect: Bearer-only header shape, no
                // X-API-Key fallback. The JWT IS the credential, so
                // there's nothing to iterate against.
                return [.bearer]
            }
        }()

        /// Per-attempt outcome used to diagnose a failed verify. Tracking
        /// this lets us give the user an actionable error ("API key is
        /// wrong", "server unreachable", "server is running but didn't
        /// route to the API") instead of dumping a raw HTML body.
        enum AttemptOutcome {
            case html                 // 200 text/html, SPA shell, auth likely missing/invalid
            case httpError(Int)       // 4xx/5xx
            case jsonDecodeFailed     // 200 JSON but shape didn't match any expected schema
            case other                // e.g., 2xx with non-JSON, non-HTML body
        }
        var attemptOutcomes: [AttemptOutcome] = []
        var lastBodySnippet: String = ""
        var lastStatus: Int?
        var lastContentType: String?
        var lastURL: URL?
        // Tracks whether we ever saw the URL produce non-API content
        // (HTML, redirects, etc.), distinguishes "wrong URL" from
        // "wrong header shape" in the diagnostic message.
        var sawNonAPIResponse = false

        modeLoop: for mode in candidateModes {
            // Per-mode tally, we only escalate to the next header
            // shape when this mode emitted at least one auth-style
            // failure (401/403). If the mode produced 200 HTML for
            // every probe, the URL points at the SPA, not the API,
            // and re-trying with different headers won't help.
            var modeAuthRejected = false
            var modeNonAuthFailures = 0

            for path in candidatePaths {
                let url = try buildURL(path: path)
                lastURL = url
                var request = URLRequest(url: url)
                headers(for: mode).forEach { request.setValue($1, forHTTPHeaderField: $0) }
                if keyCheck { DispatcharrHTTPGate.markKeyCheck(&request) }

                // A 429 throws `DispatcharrGateError.rateLimited` out of
                // here (HTTPRouter), so verify stops at the FIRST 429 and
                // reports the rate limit, never "returned the web UI"
                // after the SPA answered the legacy fallback paths
                // (measured 2026-11-09 on the receiver: five 429s, then
                // /api/version/ 200 HTML).
                let (data, response) = try await loggedData(for: request, recoverApiKey: false)

                if let http = response as? HTTPURLResponse {
                    lastStatus = http.statusCode
                    lastContentType = http.value(forHTTPHeaderField: "Content-Type")
                }

                // If it's not a 2xx, capture body snippet and try next.
                if (lastStatus ?? 0) < 200 || (lastStatus ?? 0) >= 300 {
                    let body = String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
                    lastBodySnippet = String(body.prefix(800))
                    let s = lastStatus ?? 0
                    attemptOutcomes.append(.httpError(s))
                    // Dispatcharr's own "Invalid API key" answer is proof:
                    // no other path or header shape will fare better, and
                    // each would count against the server's failed-key
                    // throttle (10 per minute per IP).
                    if s == 401, case .apiKey = auth, DispatcharrRequestGate.isDispatcharrInvalidKeyBody(body) {
                        debugLog("DispatcharrAPI verify: server answered Invalid API key on \(url.path); stopping")
                        throw APIError.unauthorized
                    }
                    if s == 401 || s == 403 {
                        modeAuthRejected = true
                    } else {
                        modeNonAuthFailures += 1
                    }
                    continue
                }

                // If it's HTML, it's almost certainly the web UI shell, not the API.
                if let ct = lastContentType?.lowercased(), ct.contains("text/html") {
                    let body = String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
                    lastBodySnippet = String(body.prefix(800))
                    attemptOutcomes.append(.html)
                    sawNonAPIResponse = true
                    continue
                }

                // Try decoding depending on endpoint.
                do {
                    let info: DispatcharrServerInfo
                    if path.contains("version") {
                        info = try decodeDispatcharrServerInfo(from: data)
                    } else if path.contains("channels/summary") {
                        _ = try decode([DispatcharrChannelSummary].self, from: data)
                        info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                    } else if path.contains("channels/channels") {
                        // Try paginated wrapper first (page_size=1), then flat array
                        if let _ = try? decode(DispatcharrResultsWrapper<DispatcharrChannel>.self, from: data) {
                            info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                        } else {
                            _ = try decode([DispatcharrChannel].self, from: data)
                            info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                        }
                    } else if path.contains("channels/groups") {
                        // Try paginated wrapper first (page_size=1), then flat array
                        if let _ = try? decode(DispatcharrResultsWrapper<DispatcharrChannelGroup>.self, from: data) {
                            info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                        } else {
                            _ = try decode([DispatcharrChannelGroup].self, from: data)
                            info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                        }
                    } else {
                        // /api/channels/ is an index document (links). Treat a JSON object with a "channels" key as valid.
                        let obj = try JSONSerialization.jsonObject(with: data)
                        if let dict = obj as? [String: Any], dict["channels"] != nil {
                            info = DispatcharrServerInfo(version: nil, serverName: "Dispatcharr")
                        } else {
                            throw APIError.decodingError(NSError(
                                domain: "DispatcharrAPI",
                                code: -3,
                                userInfo: [NSLocalizedDescriptionKey: "Expected channels index JSON object with a 'channels' key."]
                            ))
                        }
                    }
                    // Success, embed the working header shape so the
                    // caller can persist it on the server.
                    var enriched = info
                    enriched.discoveredAuthMode = mode
                    debugLog("DispatcharrAPI verify: success with auth mode .\(mode.rawValue) on \(path)")
                    // A passing key check lifts any rejected-key hold.
                    if case .apiKey(let key) = auth { DispatcharrRequestGate.shared.clearKey(key) }
                    return enriched
                } catch {
                    let body = String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
                    lastBodySnippet = String(body.prefix(800))
                    attemptOutcomes.append(.jsonDecodeFailed)
                    modeNonAuthFailures += 1
                    continue
                }
            }

            // Decide whether to try the next mode. Only iterate when
            // this mode's failure mode was auth-shaped, otherwise
            // (URL pointing at SPA, 5xx, decoding mismatch, network
            // issue) the next mode is just going to repeat the same
            // outcome and waste round-trips against the user's server.
            if !modeAuthRejected {
                debugLog("DispatcharrAPI verify: mode .\(mode.rawValue) failed without auth-error signal, stopping mode iteration")
                break modeLoop
            }
            debugLog("DispatcharrAPI verify: mode .\(mode.rawValue) was auth-rejected, trying next shape")
            _ = modeNonAuthFailures  // silence unused-variable warning when we did break
        }

        // Summarise the attempts into a user-actionable message. The
        // previous version dumped the raw HTML body into the error,
        // which (a) buried the actual cause in a wall of markup and
        // (b) didn't tell the user what to try. The most common real
        // failure modes are:
        //   • Every probe came back as HTML (SPA shell). This almost
        //     always means the API key is missing/wrong (Dispatcharr's
        //     front-door routes unauthenticated requests to the login
        //     SPA) OR the URL points at the web port but not through
        //     the `/api` prefix (e.g., a reverse proxy that strips
        //     `/api`).
        //   • 401/403 on every probe → authentication rejected (and
        //     we already auto-tried every supported header shape, so
        //     the API key itself is the most likely cause).
        //   • Everything 4xx/5xx → server error.
        //   • Mixed/other → fall back to a generic "couldn't recognise
        //     the server response" message with the last body snippet
        //     as the final diagnostic breadcrumb.
        let urlString = lastURL?.absoluteString ?? "<unknown url>"
        let firstAuthErrorCode: Int? = attemptOutcomes.compactMap {
            if case .httpError(let s) = $0, s == 401 || s == 403 { return s }
            return nil
        }.first
        let anyHTML = sawNonAPIResponse || attemptOutcomes.contains {
            if case .html = $0 { return true }
            return false
        }
        // Detect "every single probe was 401/403", strongest possible
        // wrong-API-key signal. v1.6.20 split this from the looser
        // "any auth error" path so we can distinguish "every shape we
        // tried got rejected" (almost certainly an invalid/non-admin
        // key) from "one shape worked partially and others didn't"
        // (more likely a header-shape edge case worth surfacing
        // separately, though our auto-fallback should have caught
        // those).
        let allAuth: Bool = {
            guard !attemptOutcomes.isEmpty else { return false }
            return attemptOutcomes.allSatisfy {
                if case .httpError(let s) = $0, s == 401 || s == 403 { return true }
                return false
            }
        }()

        let message: String
        if allAuth, let authCode = firstAuthErrorCode {
            message = """
                Dispatcharr rejected every authentication shape AerioTV \
                tried (HTTP \(authCode)). The server is reachable, but \
                it won't accept this Admin API Key. Most common causes:
                  • The key belongs to a user without sufficient \
                permissions. On Dispatcharr 0.23.0+ most API endpoints \
                require Admin-tier access. In Dispatcharr open User \
                Settings, check the Permissions tab to confirm the \
                user is set to Admin, then copy the key from the API \
                & XC tab.
                  • The key was rotated or deleted on the server. \
                Generate a fresh API Key from User Settings → API & XC \
                and paste it in.
                  • The Server URL is reaching a different Dispatcharr \
                instance than the one whose API Key you copied (for \
                example, a public URL routed through a different vhost \
                than the LAN URL). Verify \(urlString) points at the \
                correct deployment.
                """
        } else if let authCode = firstAuthErrorCode {
            // Mixed outcome, some auth errors, some not. Could be a
            // misconfigured reverse proxy answering some routes and
            // not others, or a deployment quirk our auto-fallback
            // didn't anticipate. Surface what we saw.
            message = """
                Dispatcharr returned HTTP \(authCode) on the API probe \
                (\(urlString)). AerioTV auto-tried every supported \
                authentication header shape (X-API-Key, Authorization: \
                ApiKey, Authorization: Bearer); every shape was \
                rejected. Either the API Key is incorrect, the user \
                lacks Admin permissions on Dispatcharr 0.23.0+, or \
                this server requires a header shape AerioTV doesn't \
                yet know about. Confirm the key is from User Settings \
                → API & XC and the user is set to Admin in the \
                Permissions tab, and that the Server URL reaches the \
                same Dispatcharr deployment.
                """
        } else if anyHTML {
            message = """
                Dispatcharr returned the web UI instead of the API. \
                This usually means one of:
                  • Your API Key is missing or incorrect. In \
                Dispatcharr open User Settings → API & XC, copy the \
                API Key, and paste it into the Admin API Key field \
                above.
                  • The Server URL points at the web app but not at \
                the API (for example, a reverse proxy that strips or \
                rewrites /api). Verify the URL works by opening \
                \(urlString) in a browser while logged out. You \
                should see a JSON error, not the Dispatcharr login \
                page.
                  • The URL is correct but the port is wrong. Confirm \
                the port matches the Dispatcharr API port on your \
                server (the default is the same port as the web UI).
                """
        } else if Self.isCloudflareTunnelError(status: lastStatus, body: lastBodySnippet) {
            // v1.6.21: Cloudflare Tunnel / origin-unreachable errors.
            // When Dispatcharr sits behind a Cloudflare Tunnel (or
            // any Cloudflare proxy) and the origin container is
            // down, Cloudflare's edge returns HTTP 5xx (commonly
            // 530 / 521 / 522 / 523) with a body describing the
            // upstream failure. The user sees this as "AerioTV
            // can't connect" but the cause is on the server side,
            // not in the API key or AerioTV. Tell them to check
            // the origin container and the Tunnel daemon.
            let statusString = lastStatus.map(String.init) ?? "<unknown status>"
            message = """
                Cloudflare can't reach your Dispatcharr server (HTTP \
                \(statusString), Cloudflare error 1033 / Tunnel \
                error). The server URL and API Key are fine; the \
                issue is between Cloudflare and your origin. Most \
                common causes:
                  • Your Dispatcharr container is stopped or \
                unresponsive. Check `docker ps` and restart if \
                needed.
                  • Your `cloudflared` (Cloudflare Tunnel) daemon \
                stopped. Restart the tunnel service.
                  • Your origin host is offline or behind a firewall \
                that's blocking Cloudflare's connector.
                AerioTV can't fix this from the client side.
                """
        } else {
            // Genuine "other" outcome, non-HTML, non-auth-error,
            // non-JSON. Surface enough detail to diagnose without
            // pasting the entire HTML body.
            let ctString = lastContentType ?? "<unknown content-type>"
            let statusString = lastStatus.map(String.init) ?? "<unknown status>"
            let snippet = lastBodySnippet.isEmpty
                ? ""
                : " Body preview: \(lastBodySnippet.prefix(160))…"
            message = """
                Couldn't recognise the server response while verifying the \
                connection. Last attempted URL: \(urlString) \
                (status: \(statusString), content-type: \(ctString)).\(snippet)
                """
        }

        throw APIError.decodingError(NSError(
            domain: "DispatcharrAPI",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: message]
        ))
    }

    /// The next page of a DRF listing, on the address the current page came
    /// from. `next` is SERVER-SUPPLIED and re-issued with the user's auth
    /// headers. Taken as-is it could carry the key to any public host (the
    /// SSRF check that used to sit here refused only loopback, RFC-1918, and
    /// metadata hosts), and DRF builds it from the address the server sees
    /// itself on, which behind a reverse proxy can be plain http or an
    /// internal host:port. RedirectAuthPolicy.reanchored keeps its path and
    /// query on `current`'s scheme, host, and port, so the key never goes
    /// anywhere the first page did not, and no request goes to a host the
    /// server named. Nil (no link) cleanly ends the pagination loops.
    private func nextPageURL(_ raw: String?, after current: URL) -> URL? {
        RedirectAuthPolicy.reanchored(raw, onto: current)
    }

    // MARK: - Pagination helper
    private func fetchAllPages<T: Decodable>(_ type: T.Type, firstPath: String) async throws -> [T] {
        var allItems: [T] = []
        var nextURL: URL? = try buildURL(path: firstPath)
        while let url = nextURL {
            var request = URLRequest(url: url)
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let (data, response) = try await loggedData(for: request)
            try validate(response: response, data: data)

            if let list = try? Self.jsonDecoder.decode([T].self, from: data) {
                allItems += list
                break
            }
            let wrapped = try decode(DispatcharrResultsWrapper<T>.self, from: data)
            allItems += wrapped.results
            if let next = nextPageURL(wrapped.next, after: url) {
                nextURL = next
            } else {
                nextURL = nil
            }
        }
        return allItems
    }

    // MARK: - Channels
    func getChannels() async throws -> [DispatcharrChannel] {
        // Dispatcharr's ChannelViewSet disables pagination when no `page` query param is present,
        // returning ALL channels in a single flat JSON array. This is faster than paginated requests
        // for large channel lists (2000+). fetchAllPages handles both flat array and paginated wrapper.
        try await fetchAllPages(DispatcharrChannel.self, firstPath: "/api/channels/channels/")
    }

    /// Fetches the channel ids that belong to a single Channel Profile.
    /// A Channel Profile is a curated subset of channels (e.g. a "Kids"
    /// profile with only age-appropriate channels). The REST endpoint
    /// `/api/channels/channels/` returns ALL channels regardless of the
    /// connected user's profile, so AerioTV filters the loaded list down
    /// to the union of the user's assigned profiles' memberships. This
    /// is a child-safety filter, so the caller fails open only on a
    /// fetch/decode error (logging a warning) and never silently widens
    /// the set on a successful-but-empty response.
    ///
    /// `/api/channels/profiles/<id>/` returns
    /// `{ id, name, channels: [<enabled channel ids>] }` where each
    /// entry matches `DispatcharrChannel.id`.
    func fetchChannelProfileChannelIDs(profileID: Int) async throws -> [Int] {
        /// Slim view of the profile detail response. Only `channels`
        /// (the enabled channel ids) is consumed; the rest is discarded.
        struct ProfileChannels: Decodable { let channels: [Int] }
        let url = try buildURL(path: "/api/channels/profiles/\(profileID)/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(ProfileChannels.self, from: data).channels
    }

    /// One entry from `/api/channels/profiles/` -- a server-defined
    /// Channel Profile the user can choose to sync (Task #189, Android
    /// parity: `DispatcharrClient.listProfiles`). `channels` carries the
    /// member channel ids; the picker only shows its count.
    struct ChannelProfileSummary: Decodable, Identifiable {
        let id: Int
        let name: String
        let channels: [Int]
    }

    /// Lists the server's Channel Profiles for the Edit Playlist picker.
    /// Plain (non-paginated) array response, same shape Android's
    /// `listProfiles` consumes in production.
    func listChannelProfiles() async throws -> [ChannelProfileSummary] {
        let url = try buildURL(path: "/api/channels/profiles/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode([ChannelProfileSummary].self, from: data)
    }

    // MARK: - Lightweight channel summary (fast guide UI)
    func getChannelSummaries() async throws -> [DispatcharrChannelSummary] {
        try await fetchAllPages(DispatcharrChannelSummary.self, firstPath: "/api/channels/summary/")
    }

    // MARK: - EPG current programs (batch)
    /// Fetches current programs. Pass `channelUUIDs` to filter by specific channels, or nil for all.
    /// Note: the Dispatcharr endpoint expects `channel_uuids` (UUID strings), not integer IDs.
    func getCurrentPrograms(channelUUIDs: [String]? = nil) async throws -> [DispatcharrCurrentProgram] {
        // This endpoint only accepts POST, GET returns 405.
        let url = try buildURL(path: "/api/epg/current-programs/")
        // Explicit 20s timeout rather than URLSession's 60s default.
        // On large Dispatcharr instances this endpoint does a
        // full-scan of epg_programs to find each channel's currently-
        // airing row, which can take 30-60+s. The client had been
        // holding the connection open the entire time; when it
        // finally gave up and closed, the server-side uwsgi worker
        // stayed pinned trying to write the response into a dead
        // socket (the "broken pipe" log lines on the user's server).
        // 20s fails fast so the worker's kill-after-client-timeout
        // fires quickly too, freeing pool capacity for other
        // requests. Callers already treat failure as non-fatal.
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if let uuids = channelUUIDs {
            request.httpBody = try JSONSerialization.data(withJSONObject: ["channel_uuids": uuids])
        } else {
            // Empty body = fetch current program for all channels.
            request.httpBody = try JSONSerialization.data(withJSONObject: [:])
        }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response)
        if let list = try? Self.jsonDecoder.decode([DispatcharrCurrentProgram].self, from: data) {
            return list
        }
        let wrapped = try decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: data)
        return wrapped.results
    }

    // MARK: - EPG Grid (guide view)
    /// Fetches the EPG grid from `/api/epg/grid/`, returns -1h to +24h of programs.
    /// The response is `{"data": [...]}` with program objects containing tvg_id, title,
    /// start_time, end_time, etc. One request replaces the multi-step approach.
    ///
    /// `lowPriority` is for the background EPG re-sweep (Logan 2026-09-12): it
    /// must never compete with a tune or the user's own guide load. Foundation's
    /// async `data(for:)` hands back no `URLSessionTask`, so `task.priority`
    /// cannot be set from here; `networkServiceType = .background` is the
    /// request-level equivalent and is what the system actually consults when it
    /// schedules the transfer.
    func getEPGGrid(start: Date? = nil, end: Date? = nil,
                    lowPriority: Bool = false) async throws -> [DispatcharrCurrentProgram] {
        // Dispatcharr 0.30 (PR #1643): `start` / `end` select an absolute
        // ISO 8601 window (either may be omitted; max 395 days). Older
        // servers ignore the parameters and answer the default -1h..+24h.
        var path = "/api/epg/grid/"
        if start != nil || end != nil {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            var items: [String] = []
            if let start { items.append("start=\(f.string(from: start))") }
            if let end { items.append("end=\(f.string(from: end))") }
            path += "?" + items.joined(separator: "&")
        }
        let url = try buildURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // v1.6.22: bumped 60s → 180s for the request, 180s → 600s
        // for the resource. jesmannstl's 2,186-channel Dispatcharr
        // instance with 19,500+ EPGData rows serializes a grid
        // response so large that the upstream uWSGI worker needs
        // 90+ seconds to assemble it; the prior 60s fail-fast was
        // too aggressive. We also see `NSURLError -1017 cannot
        // parse response` when the reverse proxy gives up on the
        // upstream and returns a truncated body. Longer timeouts
        // give the server room to finish; the client-side cost of
        // a false-positive timeout is paying it once per launch
        // (the call is non-fatal: bulk grid failure falls through
        // to lazy per-cell on the Guide tab).
        request.timeoutInterval = 180
        if lowPriority { request.networkServiceType = .background }
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }

        // v1.6.10: HTTPRouter.data so HSTS-preloaded TLD HTTP URLs work.
        // v1.7.x: dataWithJWTRetry transparently refreshes the JWT
        // access token on 401 + retries once when in `.jwtSession`
        // auth mode. No-op for `.apiKey` / `.bearer` modes. The
        // dedicated 180s/600s session that previously lived here
        // (added v1.6.21 for slow Dispatcharr deployments) was
        // redundant after the dataWithJWTRetry migration: the
        // request's own `timeoutInterval = 180` (set above) covers
        // the per-request budget, and `Self.session` already has
        // `timeoutIntervalForResource = 600`. Removed the unused
        // local session in v1.7.x.
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataWithJWTRetry(for: request)
        } catch let err as URLError where err.code.rawValue == -1017 {
            // v1.6.22: NSURLError -1017 "cannot parse response"
            // means the reverse proxy in front of Dispatcharr
            // (typically nginx) gave up on the upstream uWSGI
            // worker mid-response and returned a truncated body.
            // Surface a more actionable message than Foundation's
            // default. The user's server is overloaded; their
            // worker pool can't serialize the full 25-hour grid
            // in time. Retrying won't help unless they restart /
            // upgrade the container.
            debugLog("📺 getEPGGrid: HTTP -1017 (cannot parse response). Reverse proxy truncated the upstream response, almost always means the Dispatcharr container is overloaded and worker pool can't serialize the full grid. Retry won't help client-side; user needs to restart or scale their server.")
            throw err
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        // Try {"data": [...]} wrapper (current Dispatcharr format)
        if let dataWrapper = try? Self.jsonDecoder.decode(DispatcharrDataWrapper<DispatcharrCurrentProgram>.self, from: data) {
            return dataWrapper.data
        }
        // Try flat array
        if let list = try? Self.jsonDecoder.decode([DispatcharrCurrentProgram].self, from: data) {
            return list
        }
        // Try {"results": [...]} DRF wrapper
        let wrapped = try decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: data)
        return wrapped.results
    }

    /// Fetches every `EPGData` row from `/api/epg/epgdata/` and
    /// returns a map from the row's primary key to its `tvg_id`.
    ///
    /// Why this exists: `/api/epg/grid/` programs are keyed by the
    /// EPGData row's `tvg_id`, NOT by the channel's `tvg_id`.
    /// Channels link to EPGData via the `epg_data_id` integer FK,
    /// and on real instances 25% of channels have a `tvg_id` that
    /// disagrees with the EPGData row they point to (EPGData is
    /// set at XMLTV ingest time; Channel.tvg_id is
    /// user-configurable). Without resolving channels through
    /// `epg_data_id → EPGData.tvg_id`, those channels show up as
    /// blank rows in the guide because the grid lookup misses.
    /// ECM (Enhanced Channel Manager) uses this same pattern.
    ///
    /// EPGData can be very large (40k+ rows on a Schedules Direct
    /// + multi-source setup), so this paginates via fetchAllPages.
    /// Callers should cache the result for the life of the EPG
    /// fetch (it doesn't change between bulk grid calls).
    func getAllEPGData() async throws -> [Int: String] {
        var map: [Int: String] = [:]
        let rows = try await getAllEPGDataRows()
        map.reserveCapacity(rows.count)
        for row in rows where !row.tvgID.isEmpty {
            map[row.id] = row.tvgID
        }
        return map
    }

    /// The same rows, unreduced. GH #53 needs each row's `epg_source`
    /// as well as its `tvg_id`: an upstream XMLTV feed may only supply
    /// programmes for the channels Dispatcharr actually sourced FROM
    /// that feed, and `tvg_id` values (broadcaster strings, not GUIDs)
    /// collide freely across unrelated providers.
    func getAllEPGDataRows() async throws -> [DispatcharrEPGData] {
        try await fetchAllPages(DispatcharrEPGData.self,
                                firstPath: "/api/epg/epgdata/?page_size=500")
    }

    /// Fetches one program's rich detail (categories, rating, etc.)
    /// from `/api/epg/programs/<id>/`. v1.6.22 uses this to recover
    /// the `<category>` data that `/api/epg/grid/` deliberately
    /// strips, so the Live-TV "Tint Channel Cards" stripe and Guide
    /// grid cell tinting work on Dispatcharr-API mode without any
    /// XMLTV-stream dependency. API-only path. ~40ms per call on a
    /// typical Dispatcharr instance, so fanning out N=300+ for
    /// currently-airing programs at cap-of-4 concurrency completes
    /// in a few seconds in the background.
    func getProgramDetail(id: Int) async throws -> DispatcharrProgramDetail {
        let url = try buildURL(path: "/api/epg/programs/\(id)/")
        // v1.6.22: bumped 8s → 30s. The fan-out runs after a
        // successful bulk grid (which itself can take 90s+ on
        // overloaded servers). 8s was misaligned with that regime
        // and silently failed enrichment exactly when the grid
        // was already proving the server is responsive but slow.
        // 30s gives slow-but-alive servers room while still failing
        // fast enough on a truly dead one.
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // v1.7.x: dataWithJWTRetry handles JWT refresh on 401.
        let (data, response) = try await dataWithJWTRetry(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return try Self.jsonDecoder.decode(DispatcharrProgramDetail.self, from: data)
    }

    /// Bulk category enrichment: takes a set of program IDs and
    /// returns `[programID: categoriesString]`. Categories are
    /// joined with commas (matches the format `applyXMLTVCategories`
    /// expects). Throttled at cap-of-4 concurrency by an internal
    /// AsyncSemaphore so we don't hammer the upstream Dispatcharr
    /// uWSGI / Daphne pool. Errors per program are swallowed (we
    /// just skip enrichment for that one) so a single 5xx can't
    /// block the whole batch.
    func enrichCategories(programIDs: [Int]) async -> [Int: (categories: String?, isRepeat: Bool)] {
        guard !programIDs.isEmpty else { return [:] }
        // Android 1a279aba: one programs search answers every now-airing
        // program (about 280 detail calls per cold launch before). The
        // per-id detail call stays only for servers without the search
        // action (404/405), remembered per server for the session.
        if !NowAiringSearchSupport.isUnsupported(baseURL) {
            do {
                if let bulk = try await getNowAiringCategories(airingAt: Date()) {
                    var out: [Int: (categories: String?, isRepeat: Bool)] = [:]
                    for pid in programIDs {
                        guard let row = bulk.rows[pid] else { continue }
                        if !row.categories.isEmpty || row.isRepeat {
                            out[pid] = (row.categories.isEmpty ? nil : row.categories, row.isRepeat)
                        }
                    }
                    debugLog("[EPG-ENRICH] bulk now-airing: \(bulk.rows.count) programs in \(bulk.requests) request\(bulk.requests == 1 ? "" : "s"); \(out.count)/\(programIDs.count) wanted have data")
                    return out
                }
                NowAiringSearchSupport.markUnsupported(baseURL)
                debugLog("[EPG-ENRICH] bulk now-airing unsupported (404/405); per-program fallback for this session")
            } catch {
                // Transient failure: the next refresh retries the search.
                debugLog("[EPG-ENRICH] bulk now-airing failed: \(type(of: error)); nothing applied this pass")
                return [:]
            }
        }
        let semaphore = AsyncSemaphore(value: 4)
        var results: [Int: (categories: String?, isRepeat: Bool)] = [:]
        await withTaskGroup(of: (Int, String?, Bool).self) { group in
            for pid in programIDs {
                group.addTask { [self] in
                    await semaphore.wait()
                    defer { Task { await semaphore.signal() } }
                    do {
                        let detail = try await getProgramDetail(id: pid)
                        let cats = detail.categories.joined(separator: ",")
                        // The rerun flag rides the same fetch: the bulk grid
                        // has no is_previously_shown, only this endpoint does
                        // (mikec79, 2026-08-19), so the enrichment pass is
                        // what lights REPEAT on now-airing Direct Connect
                        // guide cells.
                        return (pid, cats.isEmpty ? nil : cats, detail.isPreviouslyShown)
                    } catch {
                        return (pid, nil, false)
                    }
                }
            }
            for await (pid, cats, rerun) in group {
                if cats != nil || rerun { results[pid] = (cats, rerun) }
            }
        }
        return results
    }

    /// GET /api/epg/programs/search/?airing_at=<now>&fields=id,custom_properties
    /// (Android DispatcharrClient.getNowAiringCategories): every program airing
    /// now in pages of 500. Nil on HTTP 404 (first page) or 405, the servers
    /// without the search action. Pages are walked by `page=N`, never `next`,
    /// which carries the server's own host and scheme (wrong behind a proxy).
    func getNowAiringCategories(airingAt: Date, maxPages: Int = 20) async throws -> (rows: [Int: NowAiringSearchParser.Row], requests: Int)? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        let at = f.string(from: airingAt).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        var all: [Int: NowAiringSearchParser.Row] = [:]
        var requests = 0
        var page = 1
        while page <= maxPages {
            let url = try buildURL(path: "/api/epg/programs/search/?airing_at=\(at)&fields=id,custom_properties&page_size=500&page=\(page)")
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "GET"
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let (data, response) = try await dataWithJWTRetry(for: request)
            requests += 1
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (code == 404 && page == 1) || code == 405 { return nil }
            guard (200..<300).contains(code) else {
                if all.isEmpty { throw APIError.serverError(code) }
                break
            }
            let parsed = NowAiringSearchParser.parse(data)
            all.merge(parsed.rows) { _, new in new }
            if !parsed.hasNext { break }
            page += 1
        }
        return (all, requests)
    }

    /// One page of `/api/epg/programs/?<query>&page_size=50`, no paging,
    /// 8 s timeout. Used by the stale-id re-resolve; empty on any failure.
    func programListingPage(query: String) async -> [DispatcharrCurrentProgram] {
        guard let url = try? buildURL(path: "/api/epg/programs/?\(query)&page_size=50") else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 8)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // Through the key broker: a 401 starts or honors the rejected-key hold.
        guard let (data, response) = try? await dataWithJWTRetry(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return [] }
        if let list = try? Self.jsonDecoder.decode([DispatcharrCurrentProgram].self, from: data) { return list }
        return (try? decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: data))?.results ?? []
    }

    // MARK: - Upcoming programs (next N programs after the current one)
    // Per-channel fetch for on-demand use (e.g. user expands a single channel card).
    func getUpcomingPrograms(tvgIDs: [String]? = nil, channelIDs: [Int]? = nil, limit: Int = .max) async throws -> [DispatcharrCurrentProgram] {
        let tvgID = tvgIDs?.first ?? ""
        let channelID = channelIDs?.first

        let queryPath: String
        if !tvgID.isEmpty {
            let encoded = tvgID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? tvgID
            queryPath = "/api/epg/programs/?tvg_id=\(encoded)&page_size=20"
        } else if let chID = channelID {
            queryPath = "/api/epg/programs/?channel=\(chID)&page_size=20"
        } else {
            return []
        }

        let url = try buildURL(path: queryPath)
        // v1.6.22: bumped 5s → 15s. The prior fail-fast was set
        // when per-cell prefetch raced the bulk grid on the same
        // worker pool; jesmannstl's overloaded server failed every
        // 5s call, tripping the circuit breaker before the bulk
        // grid even started. Now that `prefetchIfNeeded` waits for
        // `isLoading == false` (so it never races the bulk grid),
        // the per-cell budget can be more generous. 15s is short
        // enough to fail fast on a truly dead server and pair with
        // the circuit breaker, but long enough to succeed on a
        // slow-but-alive Dispatcharr that needs a few seconds per
        // channel-filtered programs query.
        var request = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // v1.6.10: HTTPRouter.data so HSTS-preloaded TLD HTTP URLs work
        // (dataWithJWTRetry routes through it, and its key broker turns a
        // 401 into the rejected-key hold instead of an ordinary failure).
        let (data, response) = try await dataWithJWTRetry(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return []
        }

        var allItems: [DispatcharrCurrentProgram] = []
        if let list = try? Self.jsonDecoder.decode([DispatcharrCurrentProgram].self, from: data) {
            allItems = list
        } else if let wrapped = try? decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: data) {
            allItems = wrapped.results
            var nextURL = nextPageURL(wrapped.next, after: url)
            var pagesLeft = 2
            while let pageURL = nextURL, pagesLeft > 0 {
                pagesLeft -= 1
                var req = URLRequest(url: pageURL)
                headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
                // v1.6.10: HTTPRouter.data so HSTS-preloaded TLD HTTP URLs work.
                guard let (pageData, pageResp) = try? await dataWithJWTRetry(for: req),
                      let pageHttp = pageResp as? HTTPURLResponse,
                      (200..<300).contains(pageHttp.statusCode) else { break }
                let page = try decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: pageData)
                allItems += page.results
                nextURL = nextPageURL(page.next, after: pageURL)
            }
        }

        let now = Date()
        let upcoming = allItems.filter {
            if !tvgID.isEmpty {
                let progTvgID = $0.tvgID ?? ""
                if progTvgID.caseInsensitiveCompare(tvgID) != .orderedSame { return false }
            }
            if let chID = channelID {
                if let progChannel = $0.channel, progChannel != chID { return false }
            }
            guard let _ = $0.startTime?.toDate(),
                  let end = $0.endTime?.toDate() else { return false }
            // Include currently-airing programs (end > now), not just future ones
            return end > now
        }
        return limit == .max ? upcoming : Array(upcoming.prefix(limit))
    }

    // MARK: - Bulk upcoming programs (all channels at once)
    // Fetches ALL programs from /api/epg/programs/ in a time window using large pages.
    // This replaces 40+ per-channel requests with ~3–5 paginated requests.
    func getBulkUpcomingPrograms(maxPages: Int = 10) async throws -> [DispatcharrCurrentProgram] {
        // Fetch all programs with a large page size, no per-channel filter.
        // The server returns programs sorted by start_time by default.
        var allItems: [DispatcharrCurrentProgram] = []
        var nextURL: URL? = try buildURL(path: "/api/epg/programs/?page_size=1000")
        var pagesLeft = maxPages

        while let url = nextURL, pagesLeft > 0 {
            pagesLeft -= 1
            var request = URLRequest(url: url)
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            // v1.6.10: HTTPRouter.data so HSTS-preloaded TLD HTTP URLs work.
            let (data, response) = try await dataWithJWTRetry(for: request, using: Self.bulkEPGSession)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { break }

            if let list = try? Self.jsonDecoder.decode([DispatcharrCurrentProgram].self, from: data) {
                allItems += list
                break // flat array = no pagination
            } else if let wrapped = try? decode(DispatcharrResultsWrapper<DispatcharrCurrentProgram>.self, from: data) {
                allItems += wrapped.results
                debugLog("📺 BulkEPG: page fetched, got \(wrapped.results.count) programs (total: \(allItems.count), hasNext: \(wrapped.next != nil))")
                if let next = nextPageURL(wrapped.next, after: url) {
                    nextURL = next
                } else {
                    nextURL = nil
                }
            } else {
                break
            }
        }

        debugLog("📺 BulkEPG: finished with \(allItems.count) total programs from \(maxPages - pagesLeft) pages")
        return allItems
    }

    // MARK: - VOD
    // Do NOT use ?no_pagination=true: some Dispatcharr builds preserve that param in every
    // DRF "next" link, causing fetchAllPages to loop through the full library while always
    // appending no_pagination=true. Rely on the next-link loop instead (same as getChannels).
    //
    // page_size: 25. Previously 100, but on large VOD libraries
    // (tens of thousands of entries), Dispatcharr's per-page
    // serialization was slow enough that individual requests timed
    // out client-side while uwsgi workers stayed pinned serializing
    // into a closed socket (see broken-pipe logs on the testing
    // server). Smaller pages = faster per-request serialization =
    // workers freed quicker. More round trips, but each is cheap.
    func getVODMovies() async throws -> [DispatcharrVODMovie] {
        try await fetchAllPages(DispatcharrVODMovie.self, firstPath: "/api/vod/movies/?page_size=100")
    }

    /// v1.6.12: cheap library-size probe used by the AddServer
    /// "Setting Up" stage. Hits `/api/vod/movies/?page_size=1` and
    /// reads the DRF wrapper's `count` field (total library size)
    /// instead of paginating the whole thing. The previous Setting
    /// Up flow called `getVODMovies()` which paginates 25/page,
    /// for a 17 000-movie Dispatcharr library that's ~700
    /// sequential HTTP calls and 2–5 minutes of staring at "Loading
    /// VOD". XC's equivalent (`get_vod_streams`) returns the full
    /// list in one call, which is why XC users never saw this hang.
    /// Returns 0 if the count field is missing, a non-zero return
    /// Fetches the EPG sources configured on the Dispatcharr server
    /// from `/api/epg/sources/` (list permission is IsStandardUser,
    /// so any API key can read it). Catch-up depth: Dispatcharr's
    /// own grid only retains a couple of days of history, but the
    /// upstream XMLTV feeds it ingests usually carry a much deeper
    /// past window, so GuideStore fetches those URLs directly and
    /// layers them on the grid the same way the manual Custom XMLTV
    /// URL override is layered.
    func getEPGSources() async throws -> [DispatcharrEPGSource] {
        try await fetchAllPages(DispatcharrEPGSource.self, firstPath: "/api/epg/sources/")
    }

    /// `/api/core/version/` -> "0.30.0". Gates features that only newer
    /// servers have (the multi-day EPG grid window). nil when the server
    /// predates the endpoint or answers with something else.
    func fetchVersion() async throws -> String? {
        struct VersionBody: Decodable { let version: String? }
        let url = try buildURL(path: "/api/core/version/")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        let (data, response) = try await dataWithJWTRetry(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(VersionBody.self, from: data).version
    }

    /// `/api/core/settings/` -> `system_settings.catchup_enabled`.
    /// Readable at user_level >= 1, so a Streamer account gets 403 and we
    /// return nil = "unknown", which never denies catch-up on its own.
    /// Catch-up needs BOTH this server-wide switch and the per-user
    /// `custom_properties.catchup_enabled`.
    func fetchSystemCatchupEnabled() async throws -> Bool? {
        let url = try buildURL(path: "/api/core/settings/")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await dataWithJWTRetry(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        // Shape varies across builds: the flag may sit at the top level or
        // under `system_settings`. Read permissively; nil = unknown.
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func flag(in dict: [String: Any]) -> Bool? {
            if let b = dict["catchup_enabled"] as? Bool { return b }
            if let nested = dict["system_settings"] as? [String: Any],
               let b = nested["catchup_enabled"] as? Bool { return b }
            return nil
        }
        if let dict = obj as? [String: Any] { return flag(in: dict) }
        // Some builds answer with a list of {key, value} setting rows.
        if let list = obj as? [[String: Any]] {
            for row in list where (row["key"] as? String) == "catchup_enabled" {
                if let b = row["value"] as? Bool { return b }
                if let s = row["value"] as? String { return !(s == "false" || s == "0") }
            }
        }
        return nil
    }

    // Cast audio, 2026-09-13: `fetchAACOutputProfile`,
    // `captureAACOutputProfile` and `refreshAACOutputProfileIfDue` are GONE.
    // Cast sessions ingest the plain stream and AC-3 / E-AC-3 passes through
    // to the receiver's own audio/mp4 SourceBuffer, so no server-side output
    // profile is ever resolved, persisted or re-resolved. The
    // `dispatcharrAACOutputProfileID` model property stays on
    // ServerConnection (untouched) rather than forcing a store migration.


    /// value here is only used cosmetically to render the stage's
    /// "Loaded N movies" detail line.
    func getVODMovieCount() async throws -> Int {
        let url = try buildURL(path: "/api/vod/movies/?page_size=1")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        // DRF paginated wrapper carries `count` even when results is
        // [...one item...]. Tolerate flat-array responses too, some
        // older Dispatcharr builds return an unwrapped list, in which
        // case we fall back to `.count` of whatever we can decode
        // (defensive only, the modern API always wraps).
        if let wrapped = try? Self.jsonDecoder.decode(DispatcharrResultsWrapper<DispatcharrVODMovie>.self, from: data) {
            return wrapped.count ?? wrapped.results.count
        }
        if let list = try? Self.jsonDecoder.decode([DispatcharrVODMovie].self, from: data) {
            return list.count
        }
        return 0
    }

    /// Series counterpart to `getVODMovieCount`. Same rationale, same
    /// wrapper fallback.
    func getVODSeriesCount() async throws -> Int {
        let url = try buildURL(path: "/api/vod/series/?page_size=1")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        if let wrapped = try? Self.jsonDecoder.decode(DispatcharrResultsWrapper<DispatcharrVODSeries>.self, from: data) {
            return wrapped.count ?? wrapped.results.count
        }
        if let list = try? Self.jsonDecoder.decode([DispatcharrVODSeries].self, from: data) {
            return list.count
        }
        return 0
    }

    /// v1.6.12: per-movie rich-metadata fetch.
    /// Hits Dispatcharr's `/api/vod/movies/<id>/provider-info/` action,
    /// which is the only endpoint that returns cast/director/backdrop/
    /// runtime/full release-date for a movie. The list endpoint is
    /// deliberately slim (just typed columns) so a 1000-movie library
    /// doesn't ship a megabyte of TMDB blobs per page.
    ///
    /// **Latency note:** this endpoint is server-side throttled to 24h
    /// per movie. The first call for a movie that's never been
    /// visited synchronously triggers `refresh_movie_advanced_data`
    /// upstream, that contacts the Xtream provider for the metadata
    /// dictionary, which can take several seconds. Subsequent calls
    /// within 24h read the cached refresh and return immediately.
    /// Callers should treat this as best-effort enrichment: render
    /// whatever's available immediately, then upgrade fields when
    /// this returns.
    func getMovieProviderInfo(movieID: Int) async throws -> DispatcharrVODMovieProviderInfo {
        let url = try buildURL(path: "/api/vod/movies/\(movieID)/provider-info/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrVODMovieProviderInfo.self, from: data)
    }

    /// v1.8.17 VOD version switching: enumerate the per-provider copies
    /// of one logical movie. Dispatcharr dedupes VOD across M3U accounts
    /// (TMDB id / IMDB id / name+year) into a single Movie row with one
    /// `M3UMovieRelation` per provider; `/providers/` returns those
    /// relations. NOT the same endpoint as `/provider-info/` (singular),
    /// which merges metadata from one chosen provider.
    ///
    /// The raw response embeds the provider account's upstream
    /// credentials inside `m3u_account.profiles`, so it deliberately
    /// bypasses `loggedData`, never let this body near the debug log.
    /// The decode keeps only display-safe fields.
    func getMovieProviders(movieID: Int) async throws -> [DispatcharrVODProviderRelation] {
        let url = try buildURL(path: "/api/vod/movies/\(movieID)/providers/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await dataWithJWTRetry(for: request)
        try validate(response: response, data: data)
        if let flat = try? decode([DispatcharrVODProviderRelation].self, from: data) {
            return flat
        }
        return try decode(DispatcharrResultsWrapper<DispatcharrVODProviderRelation>.self, from: data).results
    }

    /// v1.8.17: MEASURED properties of ONE provider copy. Same endpoint as
    /// `getMovieProviderInfo` but pinned to a relation, so each copy reports
    /// its own ffprobe results instead of the priority winner's.
    ///
    /// Same lazy-refresh caveat as its sibling: the first call for a copy the
    /// server has never inspected triggers an upstream fetch and can take
    /// seconds, then caches for 24h. Callers should treat it as progressive
    /// enrichment and render the picker before it returns.
    func getMovieProviderMedia(movieID: Int, relationID: Int) async throws -> DispatcharrVODProviderMedia {
        var comps = URLComponents(url: try buildURL(path: "/api/vod/movies/\(movieID)/provider-info/"),
                                  resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "relation_id", value: String(relationID))]
        guard let url = comps?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await dataWithJWTRetry(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrVODProviderMedia.self, from: data)
    }

    /// v1.8.17: series counterpart of `getMovieProviders` - the
    /// per-provider `M3USeriesRelation`s. Episode playback pins a copy
    /// with `m3u_account_id` only (episode relations have their own
    /// stream ids the series row doesn't know).
    func getSeriesProviders(seriesID: Int) async throws -> [DispatcharrVODProviderRelation] {
        let url = try buildURL(path: "/api/vod/series/\(seriesID)/providers/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await dataWithJWTRetry(for: request)
        try validate(response: response, data: data)
        if let flat = try? decode([DispatcharrVODProviderRelation].self, from: data) {
            return flat
        }
        return try decode(DispatcharrResultsWrapper<DispatcharrVODProviderRelation>.self, from: data).results
    }

    /// v1.6.12: same lazy-refresh contract as `getMovieProviderInfo`,
    /// but for series. Hits `/api/vod/series/<id>/provider-info/`,
    /// which Dispatcharr names internally as `series_info()`. Same
    /// 24h server-side throttle, same first-call latency caveat,
    /// the FIRST call for a series that's never been visited
    /// triggers an upstream Xtream fetch via
    /// `refresh_series_advanced_data` and can take several seconds.
    func getSeriesProviderInfo(seriesID: Int) async throws -> DispatcharrVODSeriesProviderInfo {
        let url = try buildURL(path: "/api/vod/series/\(seriesID)/provider-info/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrVODSeriesProviderInfo.self, from: data)
    }

    func getVODSeries() async throws -> [DispatcharrVODSeries] {
        try await fetchAllPages(DispatcharrVODSeries.self, firstPath: "/api/vod/series/?page_size=100")
    }

    /// Fetches VOD categories from `/api/vod/categories/`.
    /// Each category has a name and type (movie/series).
    func getVODCategories() async throws -> [DispatcharrVODCategory] {
        try await fetchAllPages(DispatcharrVODCategory.self, firstPath: "/api/vod/categories/")
    }

    // MARK: - Progressive VOD streams
    // Yields one page at a time so the UI can display partial results immediately
    // instead of waiting for the entire library to load. Critical for large libraries
    // (e.g. 20 000+ movies = 200 sequential API calls at page_size=100). The
    // smaller page size trades more round-trips for shorter per-worker hold time
    // on the Dispatcharr side, a single page_size=100 request was slow enough
    // on big libraries to pin a uwsgi worker for 10+ seconds, which under
    // concurrent load would saturate Dispatcharr's pool and freeze the
    // container.

    /// Paginated movie stream. When `category` is non-nil, appends
    /// `&category=<url-encoded-name>` so Dispatcharr returns only
    /// movies tagged with that category. Confirmed in the API schema
    /// that `/api/vod/movies/` accepts `category` as a name filter
    /// (the value is the category NAME, not its id, IDs are silently
    /// ignored). Used by `VODStore` to fetch one stream per
    /// user-enabled category and tag each movie with its real
    /// Dispatcharr category name at ingest time, fixes GH #1 where
    /// `categoryName` was previously parsed from the movie's `genre`
    /// string and therefore never matched the category picker.
    /// `itemCap` overrides the default per-stream `vodPaginationItemCap`.
    /// VODStore passes a per-category fair share so one big category can't
    /// drain the whole memory budget and starve later enabled categories.
    func getVODMoviesStream(category: String? = nil, itemCap: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODMovie], Error> {
        makePageStream(firstPath: Self.moviesPath(category: category), itemCap: itemCap)
    }

    func getVODSeriesStream(category: String? = nil, itemCap: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODSeries], Error> {
        makePageStream(firstPath: Self.seriesPath(category: category), itemCap: itemCap)
    }

    private static func moviesPath(category: String?) -> String {
        guard let category, !category.isEmpty else {
            return "/api/vod/movies/?page_size=100"
        }
        // Dispatcharr's MovieFilter.filter_category matches
        // `m3u_relations__category__name` AND `category_type` when the
        // value is `name|type`. A bare name is ambiguous (the same name
        // can exist for both a movie and a series category, unique only
        // on name+type), so pin the movie type. The `|`
        // percent-encodes to %7C inside the query value.
        let encoded = Self.categoryQueryValue(category, type: "movie")
        return "/api/vod/movies/?page_size=100&category=\(encoded)"
    }

    private static func seriesPath(category: String?) -> String {
        guard let category, !category.isEmpty else {
            return "/api/vod/series/?page_size=100"
        }
        // Same name|type filter as movies; pin the series type.
        let encoded = Self.categoryQueryValue(category, type: "series")
        return "/api/vod/series/?page_size=100&category=\(encoded)"
    }

    /// The `category` filter value: `name|type`, percent-encoded as a query
    /// value. The type is appended unless the value already ends in one, so a
    /// category whose NAME contains a pipe ("|EN| COMEDY") is still pinned to
    /// its type (Dispatcharr splits on the last pipe). `.urlQueryAllowed`
    /// leaves "+" and "&" bare, which truncated names like "APPLE+ KIDS"
    /// server-side (PR 92, OverSoft).
    static func categoryQueryValue(_ category: String, type: String) -> String {
        let typed = category.hasSuffix("|movie") || category.hasSuffix("|series")
            ? category : "\(category)|\(type)"
        return encodeQueryValue(typed)
    }

    /// Query-VALUE-safe percent encoding. `.urlQueryAllowed` describes the
    /// whole query STRING, so it leaves "&" and "+" bare; a title like
    /// "Law & Order" then truncates the DRF ?search= value server-side and
    /// the search silently misses.
    private static func encodeQueryValue(_ raw: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// Hard cap on a SEARCH walk, well below `vodPaginationItemCap`.
    /// A search is a find-this-title interaction, not a library sync: a
    /// short query like "f" matches most of the library, and the old
    /// 5,000-item budget turned it into a 50-page crawl nobody scrolls
    /// (ATV log 2026-08-17). Three pages is more results than any TV
    /// list surfaces before the user retypes.
    static let vodSearchItemCap = 300

    /// Server-side search, uses DRF's ?search= filter so items not yet locally fetched are found.
    /// `m3uAccountID`: DRF's `m3u_account` filter (`m3u_relations__m3u_account__id`),
    /// the provider filter on Movies search results (Logan 2026-09-04).
    func searchVODMoviesStream(query: String, m3uAccountID: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODMovie], Error> {
        let encoded = Self.encodeQueryValue(query)
        let account = m3uAccountID.map { "&m3u_account=\($0)" } ?? ""
        return makePageStream(firstPath: "/api/vod/movies/?search=\(encoded)\(account)&page_size=100",
                              itemCap: Self.vodSearchItemCap)
    }

    func searchVODSeriesStream(query: String, m3uAccountID: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODSeries], Error> {
        let encoded = Self.encodeQueryValue(query)
        let account = m3uAccountID.map { "&m3u_account=\($0)" } ?? ""
        return makePageStream(firstPath: "/api/vod/series/?search=\(encoded)\(account)&page_size=100",
                              itemCap: Self.vodSearchItemCap)
    }

    /// Hard cap on total items returned by a single paginated stream.
    /// v1.6.21: real-world probing of a self-hosted Dispatcharr 0.23.0
    /// found a VOD library with `count: 351,644` movies and 85,446
    /// series. Paginating the full library at 25 items/page = 14k+
    /// sequential pages = many hours of HTTP work, and any sustained
    /// load stalls the server's worker pool. Most users have well
    /// under 5k VOD items per type; this cap protects against
    /// pathological setups while keeping the typical experience
    /// unchanged. The cap is per-call, so per-category fetches each
    /// get their own 5,000-item budget.
    static let vodPaginationItemCap = 5_000

    /// Generic paginated stream, yields `[T]` for each DRF results page.
    ///
    /// **v1.6.21 changes:**
    ///
    /// - **Concurrency gate.** Previously this method created its own
    ///   `URLSession` (with a 30s request timeout), which bypassed the
    ///   shared `Self.session` and therefore the v1.6.21
    ///   `concurrencyGate` semaphore. On a Dispatcharr instance with a
    ///   large library, two paginated streams (movies + series) would
    ///   independently hammer the server with their own connection
    ///   pools. We now route through the shared session via
    ///   `loggedData(for:)` so every paginated request counts against
    ///   the global 4-concurrent cap.
    ///
    /// - **Circuit breaker.** When a page fetch times out, stop the
    ///   stream and surface a clear timeout error rather than burning
    ///   the full per-request timeout × N pages waiting on a server
    ///   that's already overwhelmed. Non-timeout errors (4xx, decoding
    ///   failures) terminate immediately as before.
    ///
    /// - **Item cap.** Stops paginating after `vodPaginationItemCap`
    ///   items have been yielded. Real-world repro on a 351k-movie
    ///   server: even with 4-concurrent gating, the full library
    ///   would take 12+ hours to enumerate, and the user would never
    ///   actually scroll through that many entries. The cap surfaces
    ///   a usable subset immediately. When the cap is hit, the
    ///   stream finishes successfully (not as an error) so the UI
    ///   shows what we did fetch.
    private func makePageStream<T: Decodable & Sendable>(firstPath: String, itemCap: Int? = nil) -> AsyncThrowingStream<[T], Error> {
        return AsyncThrowingStream { [self] continuation in
            // ATV log 2026-08-17: this producer used to be a bare
            // `Task {}`, which is UNSTRUCTURED - it is not a child of the
            // consumer's task, so cancelling the consumer (VODStore's
            // `movieSearchTask?.cancel()`, a playlist switch, leaving the
            // screen) never stopped the page walk. Typing "far from home"
            // in Movies left one detached loop per keystroke: the
            // `search=f` walk alone ran 50 pages / 51 requests over 90+
            // seconds, still paginating the whole 5,000-item library while
            // the user was watching a movie. Hold the task and cancel it
            // when the stream terminates (consumer break, cancellation, or
            // iterator deinit), and check cancellation each page so an
            // in-flight walk stops at the next boundary.
            let task = Task {
                let pageItemCap = itemCap ?? Self.vodPaginationItemCap
                guard var nextURL = try? buildURL(path: firstPath) else {
                    continuation.finish(throwing: APIError.invalidURL)
                    return
                }
                /// Consecutive timeout count for the circuit breaker.
                /// Resets on any successful page; trips at 3.
                var consecutiveTimeouts = 0
                let timeoutBreakerLimit = 3
                /// Running total of items yielded so far. Compared
                /// against `vodPaginationItemCap` after every page
                /// to gate the next iteration.
                var totalYielded = 0
                while true {
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    var request = URLRequest(url: nextURL)
                    headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                    let (data, response): (Data, URLResponse)
                    do {
                        // Routes through the shared session +
                        // concurrencyGate via loggedData(for:).
                        (data, response) = try await loggedData(for: request)
                    } catch let err {
                        if Self.isTimeoutError(err) {
                            consecutiveTimeouts += 1
                            if consecutiveTimeouts >= timeoutBreakerLimit {
                                debugLog("📺 VOD pagination: CIRCUIT BREAKER tripped after \(timeoutBreakerLimit) consecutive timeouts on \(firstPath)")
                                continuation.finish(throwing: err)
                                return
                            }
                            // Skip this page, advance via the same URL?
                            // Without a `next` link we can't progress, so
                            // bail. The breaker prevents this turning
                            // into an infinite retry loop. One timeout
                            // here means we lose at most 3 pages of data.
                            debugLog("📺 VOD pagination: timeout \(consecutiveTimeouts)/\(timeoutBreakerLimit) on \(firstPath), aborting")
                            continuation.finish(throwing: err)
                            return
                        }
                        continuation.finish(throwing: err)
                        return
                    }

                    consecutiveTimeouts = 0

                    do {
                        guard let http = response as? HTTPURLResponse else {
                            continuation.finish(throwing: APIError.invalidResponse); return
                        }
                        switch http.statusCode {
                        case 200...299: break
                        case 401, 403:
                            continuation.finish(throwing: APIError.unauthorized); return
                        case 404:
                            if let text = String(data: data, encoding: .utf8),
                               text.contains("No User matches") {
                                continuation.finish(throwing: APIError.unauthorized)
                            } else {
                                continuation.finish(throwing: APIError.serverError(404))
                            }
                            return
                        default:
                            continuation.finish(throwing: APIError.serverError(http.statusCode)); return
                        }

                        // Flat array (non-paginated response)
                        if let list = try? Self.jsonDecoder.decode([T].self, from: data) {
                            if !list.isEmpty { continuation.yield(list) }
                            continuation.finish(); return
                        }
                        // DRF paginated wrapper
                        let wrapped = try Self.jsonDecoder.decode(DispatcharrResultsWrapper<T>.self, from: data)
                        if !wrapped.results.isEmpty {
                            continuation.yield(wrapped.results)
                            totalYielded += wrapped.results.count
                        }
                        // v1.6.21 item cap: stop paginating once we've
                        // yielded enough items for the typical user.
                        // The library may have many more, but enumerating
                        // every page costs hours on pathological setups
                        // and the user wouldn't scroll through them
                        // anyway. Finishes the stream cleanly so the
                        // already-yielded items show up in the UI.
                        if totalYielded >= pageItemCap {
                            let serverTotal = wrapped.count.map { "\($0)" } ?? "unknown"
                            debugLog("📺 VOD pagination: hit item cap \(pageItemCap) for \(firstPath) (server reported total: \(serverTotal))")
                            continuation.finish()
                            return
                        }
                        if let next = nextPageURL(wrapped.next, after: nextURL) {
                            nextURL = next
                        } else {
                            continuation.finish(); return
                        }
                    } catch let err as APIError {
                        continuation.finish(throwing: err); return
                    } catch {
                        continuation.finish(throwing: error); return
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// v1.6.21: detects Cloudflare Tunnel / origin-unreachable
    /// responses (HTTP 5xx with a body that names a Cloudflare
    /// 1xxx error code). When Dispatcharr sits behind Cloudflare
    /// and the origin is dead, the user sees a generic "couldn't
    /// recognise the response" message that buries the real
    /// cause; surfacing the Cloudflare angle saves them
    /// debugging the wrong layer.
    ///
    /// Detection signals (any one is sufficient):
    ///  - Status 530 with body containing "cloudflare-1xxx"
    ///  - Body contains "Error 1033" / "Error 1016" / "Error 521"
    ///    / "Error 522" / "Error 523" / "Error 524" (the canonical
    ///    Cloudflare origin-failure codes)
    ///  - Body contains "cloudflare.com/support/troubleshooting/
    ///    http-status-codes"
    private static func isCloudflareTunnelError(status: Int?, body: String) -> Bool {
        guard let status, status >= 500 else { return false }
        let lower = body.lowercased()
        if lower.contains("cloudflare-1xxx") { return true }
        if lower.contains("cloudflare.com/support/troubleshooting/http-status-codes") { return true }
        for code in ["1033", "1016", "521", "522", "523", "524"] {
            if lower.contains("error \(code)") || lower.contains("error-\(code)") {
                return true
            }
        }
        return false
    }

    /// True if an error is a request timeout (URLError.timedOut /
    /// NSURLErrorTimedOut). Used by the v1.6.21 VOD pagination
    /// circuit breaker so it only trips on server-unresponsive
    /// signals and keeps going through transient 4xx/5xx-style
    /// failures (which it doesn't see anyway because those are
    /// surfaced as APIError).
    fileprivate static func isTimeoutError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        return false
    }

    func getVODSeriesEpisodes(seriesID: Int) async throws -> [DispatcharrVODEpisode] {
        // v1.6.16: parallel page fetch. Pre-1.6.16 this used the
        // sequential `fetchAllPages` helper which walks `next` URLs
        // one at a time, fine for a 75-episode series (1 page) but
        // a disaster for One Piece (1000+ episodes, 10+ pages, 2+
        // minutes of round-trips). Dispatcharr's wrapper exposes
        // `count` on every page, so after the first page we know
        // exactly how many more pages exist and can fetch them
        // concurrently via TaskGroup.
        //
        // Falls back to sequential `next`-walking when `count` is
        // missing (older Dispatcharr versions or cursor pagination).
        let started = Date()
        let pageSize = 100
        debugLog("[VOD-Episodes] start seriesID=\(seriesID) pageSize=\(pageSize)")
        let firstPage: DispatcharrResultsWrapper<DispatcharrVODEpisode>
        do {
            firstPage = try await fetchEpisodesPage(seriesID: seriesID,
                                                     page: 1,
                                                     pageSize: pageSize)
        } catch {
            debugLog("[VOD-Episodes] page=1 FAIL seriesID=\(seriesID) error=\(error)")
            throw error
        }
        var allItems = firstPage.results
        debugLog("[VOD-Episodes] page=1 OK seriesID=\(seriesID) results=\(firstPage.results.count) reportedCount=\(firstPage.count.map(String.init) ?? "nil") next=\(firstPage.next != nil)")

        // Dispatcharr's pagination wrapper includes `count` (total
        // items), preferred path: compute the page count and fan
        // out concurrent requests for pages 2..N.
        if let total = firstPage.count, total > allItems.count {
            let totalPages = Int(ceil(Double(total) / Double(pageSize)))
            if totalPages > 1 {
                debugLog("[VOD-Episodes] parallel fan-out seriesID=\(seriesID) total=\(total) totalPages=\(totalPages)")
                let extras: [(Int, [DispatcharrVODEpisode])]
                do {
                    extras = try await withThrowingTaskGroup(of: (Int, [DispatcharrVODEpisode]).self) { group -> [(Int, [DispatcharrVODEpisode])] in
                        for page in 2...totalPages {
                            group.addTask {
                                do {
                                    let p = try await self.fetchEpisodesPage(seriesID: seriesID,
                                                                               page: page,
                                                                               pageSize: pageSize)
                                    debugLog("[VOD-Episodes] page=\(page) OK seriesID=\(seriesID) results=\(p.results.count)")
                                    return (page, p.results)
                                } catch {
                                    debugLog("[VOD-Episodes] page=\(page) FAIL seriesID=\(seriesID) error=\(error)")
                                    throw error
                                }
                            }
                        }
                        var collected: [(Int, [DispatcharrVODEpisode])] = []
                        for try await pair in group { collected.append(pair) }
                        // Re-sort by page index so caller-side seasonNumber
                        // / episodeNumber sorts stay deterministic.
                        return collected.sorted { $0.0 < $1.0 }
                    }
                } catch {
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    debugLog("[VOD-Episodes] FAN-OUT FAIL seriesID=\(seriesID) elapsed=\(elapsed)ms error=\(error)")
                    throw error
                }
                for (_, results) in extras {
                    allItems.append(contentsOf: results)
                }
            }
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            debugLog("[VOD-Episodes] DONE (parallel) seriesID=\(seriesID) episodes=\(allItems.count) elapsed=\(elapsed)ms")
            return allItems
        }

        // Compatibility path: no `count` field, walk `next` URLs
        // sequentially. This is the original `fetchAllPages` flow
        // preserved for older Dispatcharr versions that may strip
        // `count` from the response wrapper.
        debugLog("[VOD-Episodes] no count, falling back to sequential next-walk seriesID=\(seriesID)")
        var nextURLString = firstPage.next
        var pageIdx = 2
        // Each link is re-anchored onto the page before it (nextPageURL),
        // starting from the address the first page came from.
        var currentPage = try buildURL(path: "/api/vod/episodes/")
        while let nextURL = nextPageURL(nextURLString, after: currentPage) {
            currentPage = nextURL
            do {
                var request = URLRequest(url: nextURL)
                headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                let (data, response) = try await loggedData(for: request)
                try validate(response: response, data: data)
                let wrapped = try decode(DispatcharrResultsWrapper<DispatcharrVODEpisode>.self, from: data)
                debugLog("[VOD-Episodes] page=\(pageIdx) OK (sequential) seriesID=\(seriesID) results=\(wrapped.results.count)")
                allItems.append(contentsOf: wrapped.results)
                nextURLString = wrapped.next
                pageIdx += 1
            } catch {
                debugLog("[VOD-Episodes] page=\(pageIdx) FAIL (sequential) seriesID=\(seriesID) error=\(error)")
                throw error
            }
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        debugLog("[VOD-Episodes] DONE (sequential) seriesID=\(seriesID) episodes=\(allItems.count) elapsed=\(elapsed)ms")
        return allItems
    }

    /// Helper for `getVODSeriesEpisodes`, fetch a specific
    /// numbered page and return the raw wrapper. Kept private here
    /// because the parallel-fan-out logic is specific to the
    /// episodes endpoint; other paginated endpoints still use the
    /// sequential `fetchAllPages` helper.
    private func fetchEpisodesPage(seriesID: Int,
                                    page: Int,
                                    pageSize: Int) async throws -> DispatcharrResultsWrapper<DispatcharrVODEpisode> {
        // NOT /api/vod/series/<id>/episodes/: that action ignores paging,
        // runs a provider query per episode and embeds the whole series
        // record (custom_properties included) in every row, so a
        // long-running show never answers inside the timeout (Android
        // Streamer, 2026-09-02). The episode list endpoint filters by
        // series, paginates, and orders by season/episode.
        let path = "/api/vod/episodes/?series=\(seriesID)&page=\(page)&page_size=\(pageSize)"
            + "&ordering=season_number,episode_number"
        let url = try buildURL(path: path)
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        // Some endpoints return a flat array when there's only one
        // page worth of items. Normalise to the wrapper shape so
        // the caller can branch on `count` uniformly.
        if let flat = try? Self.jsonDecoder.decode([DispatcharrVODEpisode].self, from: data) {
            return DispatcharrResultsWrapper(results: flat, next: nil, count: flat.count)
        }
        return try decode(DispatcharrResultsWrapper<DispatcharrVODEpisode>.self, from: data)
    }

    // MARK: - Proxy stream URLs
    /// Client-minted VOD session id, baked into pinned URLs. Mirrors the
    /// server's own format (vod_<millis>_<rand>). WHY (2026-08-26, read
    /// from Dispatcharr 0.29.0 source): a request WITHOUT a session id
    /// runs idle-session adoption first, and the match scoring
    /// (content+10, ip+5, ua+3, empty-timeshift+7, threshold 13) adopts
    /// ANY idle session for the same movie - content+timeshift alone
    /// scores 17 - throwing the stream_id/m3u_account_id pin away. So a
    /// version switch kept riding the OLD session's provider, and even
    /// another device's session could capture ours. A session id in the
    /// PATH skips adoption entirely and the pin is honored per request.
    private static func mintVODSession() -> String {
        "vod_\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
    }

    func proxyMovieURL(uuid: String, preferredStreamID: Int? = nil, m3uAccountID: Int? = nil) -> URL? {
        // Session id in the path (see mintVODSession): pins survive, and
        // the server skips its 301-to-session redirect round trip.
        var urlString = baseURL + "/proxy/vod/movie/\(uuid)/\(Self.mintVODSession())"
        // v1.8.17 version switching: m3u_account_id pins the provider copy
        // (server matches stream_id first, then account, else priority
        // failover). Omitting both keeps server-side priority + failover.
        var params: [String] = []
        if let sid = preferredStreamID { params.append("stream_id=\(sid)") }
        if let aid = m3uAccountID { params.append("m3u_account_id=\(aid)") }
        if !params.isEmpty { urlString += "?" + params.joined(separator: "&") }
        return URL(string: urlString)
    }

    func proxyEpisodeURL(uuid: String, preferredStreamID: Int? = nil, m3uAccountID: Int? = nil) -> URL? {
        var urlString = baseURL + "/proxy/vod/episode/\(uuid)/\(Self.mintVODSession())"
        var params: [String] = []
        if let sid = preferredStreamID { params.append("stream_id=\(sid)") }
        if let aid = m3uAccountID { params.append("m3u_account_id=\(aid)") }
        if !params.isEmpty { urlString += "?" + params.joined(separator: "&") }
        return URL(string: urlString)
    }

    // MARK: - Live TV proxy URLs (FFmpeg)

    /// MPEG-TS stream by *stream UUID* (works for direct playback; may bypass Dispatcharr failover logic).
    func proxyTSStreamURL(uuid: String) -> URL? {
        // v1.7.x: pin `?output_format=mpegts` so an admin-set per-user /
        // server fmp4 default can't change the container under our
        // libmpv TS path (Dispatcharr v0.25.0+). Harmless on older servers.
        let urlString = baseURL + "/proxy/ts/stream/\(uuid)?output_format=mpegts"
        return URL(string: urlString)
    }

    /// MPEG-TS stream by *channel UUID* (preferred for reliability + server-side failover).
    /// This keeps iOS tied to the channel container so Dispatcharr can fail over between providers/streams.
    func proxyTSChannelURL(channelUUID: String) -> URL? {
        // v1.7.x: same `output_format=mpegts` pin as proxyTSStreamURL.
        let urlString = baseURL + "/proxy/ts/channel/\(channelUUID)?output_format=mpegts"
        return URL(string: urlString)
    }

    /// Build ordered live-stream URL attempts for a Dispatcharr channel.
    /// HLS first (adaptive bitrate, better buffering), then TS as fallback.
    /// The /proxy/ts/channel/ endpoint doesn't exist in Dispatcharr, skip it.
    func liveProxyURLAttempts(for channel: DispatcharrChannel) -> [URL] {
        guard let uuid = channel.uuid, !uuid.isEmpty else { return [] }
        var out: [URL] = []
        // HLS preferred, adaptive bitrate handles network jitter better than raw TS
        if let u = URL(string: baseURL + "/proxy/hls/stream/\(uuid).m3u8") { out.append(u) }
        if let u = URL(string: baseURL + "/proxy/hls/stream/\(uuid)") { out.append(u) }
        // TS fallback, direct MPEG-TS stream
        if let u = proxyTSStreamURL(uuid: uuid) { out.append(u) }
        return out
    }

    /// True when the API key may go to [url]: it is on one of THIS server's
    /// own addresses (`ownAddresses`: its public base and LAN local URLs;
    /// the API's own base when none are passed) by RedirectAuthPolicy's
    /// rule, host AND effective port, http to https only from 80 to 443 or
    /// on the same port, never https to http. The auth boundary for
    /// playback URLs: Dispatcharr's 301 hands back a one-time session URL
    /// that needs no further auth, so anything that resolved OFF the
    /// server's own addresses must never receive the API key (Android
    /// parity: AerioTV-Android ee06e17, audit finding #38 - a hostile
    /// server response or cleartext-LAN MITM could otherwise bounce the key
    /// to an arbitrary public third-party host, which `validateAbsoluteURL`
    /// deliberately permits for playback). This used to compare the host
    /// alone against every configured server's hosts, so another service on
    /// a different port of an own host, or another configured server, got
    /// the key too.
    private func isOwnAddress(_ url: URL, ownAddresses: [URL]) -> Bool {
        let own = ownAddresses.isEmpty ? [URL(string: baseURL)].compactMap { $0 } : ownAddresses
        return RedirectAuthPolicy.isOwnAddress(url, ownAddresses: own)
    }

    /// Whether a player handed `resolved` (from `resolveFinalURLForPlayback`
    /// on `original`) may also get the sign-in headers: only on one of the
    /// server's own addresses, and never when the walk went from https to
    /// http. AVPlayer sends its asset headers with every request it makes,
    /// so this is the only gate those headers get.
    func playbackKeepsSignIn(from original: URL, to resolved: URL, ownAddresses: [URL]) -> Bool {
        isOwnAddress(resolved, ownAddresses: ownAddresses)
            && !RedirectAuthPolicy.isDowngrade(from: original, to: resolved)
    }

    /// Resolve Dispatcharr proxy URLs that redirect to a session-based path.
    /// Some media players (and some CDN/proxy setups) behave better when given the final URL up-front.
    /// `ownAddresses`: the server's own addresses (ServerConnection.ownAddresses),
    /// the only places a hop may carry the API key.
    func resolveFinalURLForPlayback(_ url: URL, ownAddresses: [URL]) async throws -> URL {
        if DispatcharrRequestGate.shared.isHeldServer(url) { throw DispatcharrRequestGate.heldRefusal() }
        var current = url
        var previous: URL?
        var redirects = 0

        while redirects < 5 {
            var req = URLRequest(url: current)
            // Use a tiny ranged GET so servers that don’t support HEAD still respond quickly.
            req.httpMethod = "GET"
            req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            // Auth rides only to the server's own addresses; a foreign hop
            // (already vetted against private/loopback ranges below) gets
            // an anonymous probe - session URLs need no auth, and the API
            // key must never be replayed off-origin, nor on a hop that went
            // from https to http (RedirectAuthPolicy).
            let sentAuth = playbackKeepsSignIn(from: url, to: current, ownAddresses: ownAddresses)
                && !RedirectAuthPolicy.isDowngrade(from: previous, to: current)
            if sentAuth {
                // This probe can be the request that opens the server's VOD
                // session, whose Authorization header Dispatcharr forwards
                // to the provider: the key goes as X-API-Key only.
                RedirectAuthPolicy.vodStreamHeaders(headers, url: current).forEach {
                    req.setValue($1, forHTTPHeaderField: $0)
                }
            } else {
                req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            }

            // Prevent URLSession from auto-following so we can capture the redirected Location.
            let (data, response) = try await session.data(for: req, delegate: RedirectBlocker())
            guard let http = response as? HTTPURLResponse else { return current }

            if (300...399).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location"),
               let located = URL(string: loc, relativeTo: current)?.absoluteURL,
               case let next = (sentAuth ? RedirectAuthPolicy.tlsUpgraded(located, previous: current, original: url) : nil) ?? located,
               let safeNext = VODService.validateAbsoluteURL(next, serverHost: URL(string: baseURL)?.host) {
                // A same-host http Location from this https walk (Dispatcharr
                // behind a TLS proxy it does not trust) is walked as https,
                // so the session URL the player gets is https and keeps the
                // key (RedirectAuthPolicy.tlsUpgraded).
                // SSRF guard: never follow a redirect to a loopback/private/
                // metadata host with the API key attached. A rejected 3xx falls
                // through to `return response.url ?? current` (last-good URL).
                previous = current
                current = safeNext
                redirects += 1
                continue
            }

            // If we got a playable 2xx/206 response, use the final request URL.
            if (200...299).contains(http.statusCode) {
                // Some servers may return an empty body for the first ranged request; that’s fine.
                _ = data
                return response.url ?? current
            }

            // Auth failures should still surface clearly.
            if http.statusCode == 401 || http.statusCode == 403 {
                throw APIError.unauthorized
            }

            // Any other status: bail with the current URL.
            return response.url ?? current
        }

        return current
    }

    /// URLSession delegate that blocks automatic redirects so we can inspect Location.
    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: - Channel Groups
    func getChannelGroups() async throws -> [DispatcharrChannelGroup] {
        // Omit page param, Dispatcharr returns all groups unpaginated when no page param is present.
        // fetchAllPages handles both flat-array and paginated responses transparently.
        try await fetchAllPages(DispatcharrChannelGroup.self, firstPath: "/api/channels/groups/")
    }

    // MARK: - M3U Export URL
    func m3uURL(userID: Int? = nil) -> URL? {
        var path = "/output/m3u"
        if let id = userID { path += "?user_id=\(id)" }
        return URL(string: baseURL + path)
    }

    // MARK: - Recordings / DVR
    //
    // Dispatcharr DVR maps to `apps/channels/api_urls.py`, recordings
    // ViewSet at `/api/channels/recordings/`. Schedule with a POST, poll
    // with a GET, stop in-flight with POST /{id}/stop/, cancel or delete
    // with DELETE /{id}/, stream the file via GET /{id}/file/ (AllowAny,
    // HTTP Range, safe to hand straight to MPV).
    //
    // **Pre/post-roll gotcha:** If the POST body includes
    // `custom_properties.program` (a dict), Dispatcharr's serializer
    // applies the server's *global* pre/post offset on top. When the user
    // picks a per-recording buffer in AerioTV, we must ALREADY have
    // adjusted `start_time`/`end_time` on the client AND omit the
    // `program` key (we still set title/description as flat keys so the
    // admin UI shows metadata). Callers should honor that by calling
    // `createRecording` with `applyServerOffsets: false` when the user
    // has chosen a custom buffer.

    /// Dispatcharr-native recording object. Only the fields we actually
    /// consume are exposed here, `custom_properties` is a free-form
    /// JSON dict, so we parse it via JSONSerialization on a per-instance
    /// basis rather than defining a rigid Codable shape that would
    /// break when the server adds new keys.
    struct Recording: Sendable {
        let id: Int
        let channel: Int
        let startTime: Date
        let endTime: Date
        let taskID: String?
        let status: String?
        let filePath: String?
        let fileName: String?
        /// Server-provided playback URL (relative path, e.g.
        /// `/api/channels/recordings/<id>/file/` for completed
        /// recordings, or `/api/channels/recordings/<id>/hls/index.m3u8`
        /// for in-progress ones once the new DVR pipeline is enabled
        /// on the server). v1.6.22: replaced our hardcoded
        /// `/file/` URL with this server-provided value so we can
        /// hand mpv the right URL whether the recording is still
        /// being captured or already finalized. Nil on older
        /// Dispatcharr deployments that don't emit this field;
        /// callers should fall back to the constructed `/file/`
        /// path in that case.
        let fileURL: String?
        let programTitle: String?
        let programDescription: String?
        let comskip: Bool
        /// DVR tab metadata (Dispatcharr 0.30 DVR pipeline). `posterURL`
        /// may be relative to the server (`/media/...`) or absolute (TMDB).
        let posterURL: String?
        let subTitle: String?
        let season: Int?
        let episode: Int?
        let rating: String?
        /// Every EPG category carried on the recording, comma-joined (the
        /// Program Info pills split on that; Android joins the same way).
        let category: String?
        /// Dispatcharr's programme id for the recording: a top-level
        /// `program` / `epg_program` / `program_id` FK, else the nested
        /// `custom_properties.program.id`. The guide row's id goes stale
        /// once the server purges the aired programme (404, Logan
        /// 2026-09-10); this one lives with the recording.
        let programID: Int?
        /// custom_properties.bytes_written, set when the recording ends.
        let bytesWritten: Int64?
        /// custom_properties.stream_info, captured from the live proxy at
        /// the end of the recording (codec, resolution, fps, bitrates).
        let videoCodec: String?
        let videoResolution: String?
        let videoFrameRate: Double?
        let videoBitrateKbps: Double?
        let audioCodec: String?
        let audioChannels: String?

        /// Parses a single recording out of an already-deserialized JSON
        /// object. Returns nil if required fields are missing.
        init?(dict: [String: Any]) {
            guard let id = dict["id"] as? Int,
                  let channel = dict["channel"] as? Int,
                  let startStr = dict["start_time"] as? String,
                  let endStr = dict["end_time"] as? String else {
                return nil
            }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            func parseDate(_ s: String) -> Date? {
                iso.date(from: s) ?? isoPlain.date(from: s)
            }
            guard let start = parseDate(startStr), let end = parseDate(endStr) else {
                return nil
            }
            self.id = id
            self.channel = channel
            self.startTime = start
            self.endTime = end
            self.taskID = dict["task_id"] as? String

            let props = dict["custom_properties"] as? [String: Any] ?? [:]
            self.status = props["status"] as? String
            self.filePath = props["file_path"] as? String
            self.fileName = props["file_name"] as? String
            // v1.6.22: prefer `output_file_url` if present (the
            // remuxed final file for completed recordings). Both
            // are populated by the new DVR pipeline; for in-progress
            // recordings only `file_url` is set and points at the
            // HLS playlist. Older Dispatcharr builds emit only
            // `file_url`, also fine.
            self.fileURL = (props["output_file_url"] as? String)
                ?? (props["file_url"] as? String)
            let program = props["program"] as? [String: Any]
            if let program {
                self.programTitle = program["title"] as? String
                self.programDescription = program["description"] as? String
            } else {
                self.programTitle = props["title"] as? String
                self.programDescription = props["description"] as? String
            }
            self.comskip = (props["comskip"] as? Bool) ?? false
            self.posterURL = props["poster_url"] as? String
            self.subTitle = (program?["sub_title"] as? String) ?? (props["sub_title"] as? String)
            func intValue(_ any: Any?) -> Int? {
                if let i = any as? Int { return i }
                if let s = any as? String { return Int(s) }
                return nil
            }
            self.season = intValue(props["season"]) ?? intValue(program?["season"])
            self.episode = intValue(props["episode"]) ?? intValue(program?["episode"])
            self.rating = props["rating"] as? String
            let cats = ((program?["categories"] as? [String]) ?? (props["categories"] as? [String]))?
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            self.category = (cats?.isEmpty == false ? cats?.joined(separator: ",") : nil)
                ?? (program?["category"] as? String)
            self.programID = intValue(dict["program"]) ?? intValue(dict["epg"]) ?? intValue(dict["epg_program"])
                ?? intValue(dict["program_id"]) ?? intValue(program?["id"])
            func doubleValue(_ any: Any?) -> Double? {
                if let d = any as? Double { return d }
                if let i = any as? Int { return Double(i) }
                if let s = any as? String { return Double(s) }
                return nil
            }
            self.bytesWritten = doubleValue(props["bytes_written"]).map { Int64($0) }
            let info = props["stream_info"] as? [String: Any] ?? [:]
            self.videoCodec = info["video_codec"] as? String
            if let res = info["resolution"] as? String, !res.isEmpty {
                self.videoResolution = res
            } else if let w = doubleValue(info["width"]), let h = doubleValue(info["height"]), w > 0, h > 0 {
                self.videoResolution = "\(Int(w))x\(Int(h))"
            } else {
                self.videoResolution = nil
            }
            self.videoFrameRate = doubleValue(info["source_fps"])
            self.videoBitrateKbps = doubleValue(info["video_bitrate"])
            self.audioCodec = info["audio_codec"] as? String
            self.audioChannels = info["audio_channels"] as? String
        }
    }

    /// Schedules a new recording on the Dispatcharr server.
    ///
    /// - Parameters:
    ///   - channelID: Dispatcharr integer channel ID (NOT the UUID some
    ///     other code paths use, the DRF serializer rejects UUIDs).
    ///   - startTime: Effective start. If `applyServerOffsets` is false
    ///     this should already include the user's pre-roll adjustment.
    ///   - endTime: Effective end. Same rule for post-roll.
    ///   - title: Program title (written into `custom_properties`).
    ///   - description: Program description.
    ///   - applyServerOffsets: When true, the `program` subdict is sent
    ///     and Dispatcharr applies its global pre/post offsets on top.
    ///     When false, we flatten title/description and omit `program`
    ///     so the server leaves our start/end alone.
    /// - Returns: The created `Recording`.
    func createRecording(channelID: Int,
                         startTime: Date,
                         endTime: Date,
                         title: String,
                         description: String,
                         applyServerOffsets: Bool,
                         comskip: Bool = false) async throws -> Recording {
        let url = try buildURL(path: "/api/channels/recordings/")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var customProps: [String: Any] = [:]
        if applyServerOffsets {
            // Server will read program.start_time/end_time and apply its
            // configured DVR offsets. We pass our own start/end as the
            // program window so the server's math lines up.
            customProps["program"] = [
                "title": title,
                "description": description,
                "start_time": iso.string(from: startTime),
                "end_time": iso.string(from: endTime)
            ]
        } else {
            // We've already adjusted start/end on the client; omit the
            // `program` key so Dispatcharr doesn't double-apply offsets.
            // Flatten title/description so the admin UI still shows them.
            customProps["title"] = title
            customProps["description"] = description
        }
        if comskip {
            customProps["comskip"] = true
        }

        let body: [String: Any] = [
            "channel": channelID,
            "start_time": iso.string(from: startTime),
            "end_time": iso.string(from: endTime),
            "custom_properties": customProps
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decodeRecording(from: data)
    }

    // MARK: Series rules (Dispatcharr DVR)

    /// A DVR series rule, `POST /api/channels/series-rules/`. The server
    /// upserts by (tvg_id, title, epg_source_id) and stores it in
    /// CoreSettings; matching episodes are scheduled by `evaluateSeriesRules`.
    struct SeriesRule {
        enum Mode: String { case all, new }
        enum TitleMode: String, CaseIterable { case exact, contains, search, regex }
        enum DescriptionMode: String, CaseIterable { case contains, search, regex }
        var tvgID: String?            // nil: match across every channel
        var mode: Mode = .all
        var untaggedIsNew = false     // mode .new: untagged programs count as new
        var title: String
        var titleMode: TitleMode = .exact
        var description: String = ""
        var descriptionMode: DescriptionMode = .contains
        var channelID: Int?           // pin recordings to this channel
    }

    func createSeriesRule(_ rule: SeriesRule) async throws {
        let url = try buildURL(path: "/api/channels/series-rules/")
        var body: [String: Any] = [
            "mode": rule.mode.rawValue,
            "title": rule.title,
            "title_mode": rule.titleMode.rawValue,
            "description": rule.description,
            "description_mode": rule.descriptionMode.rawValue,
        ]
        if let tvg = rule.tvgID, !tvg.isEmpty { body["tvg_id"] = tvg }
        if rule.mode == .new, rule.untaggedIsNew { body["untagged_is_new"] = true }
        if let ch = rule.channelID { body["channel_id"] = ch }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
    }

    /// `POST /api/channels/series-rules/evaluate/`: schedules the episodes
    /// the rules match right now (the web UI calls this after saving a
    /// rule; the server deliberately does not). Returns the count scheduled.
    @discardableResult
    func evaluateSeriesRules(tvgID: String?) async throws -> Int {
        let url = try buildURL(path: "/api/channels/series-rules/evaluate/")
        var body: [String: Any] = [:]
        if let tvgID, !tvgID.isEmpty { body["tvg_id"] = tvgID }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return json?["scheduled"] as? Int ?? 0
    }

    /// Lists all recordings on the server. Filter client-side on status.
    func listRecordings() async throws -> [Recording] {
        let url = try buildURL(path: "/api/channels/recordings/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decodeRecordingArray(from: data)
    }

    /// Fetches a single recording by ID, used for polling status during
    /// an in-progress recording.
    func getRecording(id: Int) async throws -> Recording {
        let url = try buildURL(path: "/api/channels/recordings/\(id)/")
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decodeRecording(from: data)
    }

    /// Stops an in-flight recording early, keeping the partial file on
    /// disk. If the user wants the partial gone, follow up with
    /// `deleteRecording`.
    func stopRecording(id: Int) async throws {
        let url = try buildURL(path: "/api/channels/recordings/\(id)/stop/")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
    }

    /// Deletes a recording. For scheduled rows this is a plain cancel;
    /// for completed rows Dispatcharr also removes the file from disk,
    /// so there is no "keep but unschedule" path, the file is gone
    /// after this call.
    func deleteRecording(id: Int) async throws {
        let url = try buildURL(path: "/api/channels/recordings/\(id)/")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
    }

    // MARK: - Switch Stream

    /// Lists a channel's member streams, highest priority first, keyed by
    /// the channel's INTEGER pk (`DispatcharrChannel.id`, NOT the uuid).
    /// Dispatcharr returns a plain JSON array; we also tolerate a paginated
    /// `{ "results": [...] }` envelope in case the server pages this route.
    func getChannelStreams(channelID: Int) async throws -> [DispatcharrStream] {
        let url = try buildURL(path: "/api/channels/channels/\(channelID)/streams/")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        if let arr = try? Self.jsonDecoder.decode([DispatcharrStream].self, from: data) {
            return arr
        }
        return try decode(DispatcharrResultsWrapper<DispatcharrStream>.self, from: data).results
    }

    /// Switches the channel's active upstream. Keyed by the channel UUID
    /// (the same `<uuid>` used in `/proxy/ts/stream/<uuid>`). Server-side
    /// `@permission_classes([IsAdmin])`, a non-admin account gets 403.
    /// Dispatcharr swaps the upstream in place behind the unchanged proxy
    /// connection (a mid-stream TS discontinuity, no EOF); libmpv follows
    /// it on its own, so the caller does NOT reload the player after this.
    @discardableResult
    func changeStream(channelUUID: String, streamID: Int) async throws -> String? {
        let url = try buildURL(path: "/proxy/ts/change_stream/\(channelUUID)")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: ["stream_id": streamID])
        let (data, response) = try await loggedData(for: request)
        try validateKeepingReason(response: response, data: data)
        // The response carries the resolved upstream `url` Dispatcharr switched
        // to plus an `owner` flag. We confirm the switch by polling /status.url
        // against the url (the event-path bug leaves stream_id stale, so url is
        // the only trustworthy signal). `owner` tells us whether this request
        // hit the channel's owner worker, only then does Dispatcharr rewrite
        // the stream_id its Stats card reads, so we log it to explain any
        // lingering Stats staleness. Best-effort decode; nil just skips the gate.
        let decoded = try? Self.jsonDecoder.decode(DispatcharrChangeStreamResponse.self, from: data)
        let ownerStr = decoded?.owner.map(String.init) ?? "unknown"
        debugLog("[SwitchStream] change_stream stream_id=\(streamID) owner=\(ownerStr) (owner=true → Stats reflects; owner=false → Stats stays stale until re-tune)")
        return decoded?.url
    }

    /// Saves a new member-stream order for a channel (Switch Stream reorder,
    /// admin only). `PATCH /api/channels/channels/<id>/` with `streams`:
    /// Dispatcharr's `ChannelSerializer.update` rewrites each
    /// `ChannelStream.order` from the list index and DELETES any link not in
    /// the list, so `streamIDs` must hold every member stream, not just the
    /// moved ones. `partial_update` is `IsAdmin` server side.
    func updateChannelStreamOrder(channelID: Int, streamIDs: [Int]) async throws {
        let url = try buildURL(path: "/api/channels/channels/\(channelID)/")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "PATCH"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["streams": streamIDs])
        let (data, response) = try await loggedData(for: request)
        try validateKeepingReason(response: response, data: data)
    }

    /// Mark as Radio Channel (admin only): `PATCH /api/channels/channels/<id>/`
    /// with `is_radio`. Dispatcharr's PatchedChannel takes the field alone;
    /// `partial_update` is `IsAdmin` server side.
    @discardableResult
    func updateChannelRadioFlag(channelID: Int, isRadio: Bool) async throws -> Int {
        let url = try buildURL(path: "/api/channels/channels/\(channelID)/")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "PATCH"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["is_radio": isRadio])
        let (data, response) = try await loggedData(for: request)
        try validateKeepingReason(response: response, data: data)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// Reads `/proxy/ts/status/<uuid>` for the channel's live upstream.
    /// `url` is reliably updated on a stream switch; `streamID` is NOT (the
    /// owner:false event path never rewrites it, so it stays stale ~20s),
    /// use it only to seed the current-stream mark before any in-session
    /// switch, never to confirm one.
    /// `/api/accounts/users/me/`, for the fields the session-limit
    /// verification needs: the account's own id and its stream_limit
    /// (0 / absent = unlimited).
    func getCurrentUserLimits() async throws -> DispatcharrUserLimits {
        let url = try buildURL(path: "/api/accounts/users/me/")
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrUserLimits.self, from: data)
    }

    /// `/proxy/ts/status` (admin): every live channel the proxy is
    /// running, with its connected clients (user id + connect time).
    /// The only server-side view of who is holding this account's
    /// sessions. Admin-gated: a non-admin account gets 401/403, which
    /// the caller treats as "unverifiable".
    func getLiveProxyStatus() async throws -> DispatcharrLiveProxyStatus {
        let url = try buildURL(path: "/proxy/ts/status")
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrLiveProxyStatus.self, from: data)
    }

    func getChannelStatus(channelUUID: String) async throws -> DispatcharrChannelStatus {
        let url = try buildURL(path: "/proxy/ts/status/\(channelUUID)")
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try decode(DispatcharrChannelStatus.self, from: data)
    }

    /// Lists the server's M3U source accounts so a stream's `m3u_account`
    /// integer id can be resolved to a display name (the source label the
    /// Dispatcharr WebUI shows). Admin endpoint; tolerates a `results`
    /// envelope as well as a plain array.
    func getM3UAccounts() async throws -> [DispatcharrM3UAccount] {
        let url = try buildURL(path: "/api/m3u/accounts/")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        if let arr = try? Self.jsonDecoder.decode([DispatcharrM3UAccount].self, from: data) {
            return arr
        }
        return try decode(DispatcharrResultsWrapper<DispatcharrM3UAccount>.self, from: data).results
    }

    /// Triggers comskip (commercial detection/removal) on a completed
    /// recording. Dispatcharr handles the processing server-side.
    func applyComskip(id: Int) async throws {
        let url = try buildURL(path: "/api/channels/recordings/\(id)/comskip/")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
    }

    /// Playback URL for a completed recording. The endpoint is
    /// `AllowAny` on the server (no auth), supports HTTP Range, and
    /// serves the raw media file, safe to hand directly to MPV.
    func recordingPlaybackURL(id: Int) -> URL? {
        URL(string: baseURL + "/api/channels/recordings/\(id)/file/")
    }

    private func decodeRecording(from data: Data) throws -> Recording {
        let obj = try JSONSerialization.jsonObject(with: data)
        guard let dict = obj as? [String: Any], let rec = Recording(dict: dict) else {
            let snippet = String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? "<non-utf8>"
            DebugLogger.shared.log("DispatcharrAPI.Recording decode failed, payload: \(snippet)",
                                   category: "Network", level: .error)
            throw APIError.decodingError(NSError(domain: "DispatcharrAPI",
                                                 code: -4,
                                                 userInfo: [NSLocalizedDescriptionKey: "Malformed recording response"]))
        }
        return rec
    }

    private func decodeRecordingArray(from data: Data) throws -> [Recording] {
        let obj = try JSONSerialization.jsonObject(with: data)
        // Accept either a flat array or a paginated {results: [...]} wrapper.
        let rawArray: [[String: Any]]
        if let arr = obj as? [[String: Any]] {
            rawArray = arr
        } else if let dict = obj as? [String: Any], let arr = dict["results"] as? [[String: Any]] {
            rawArray = arr
        } else {
            let snippet = String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? "<non-utf8>"
            DebugLogger.shared.log("DispatcharrAPI.listRecordings decode failed, payload: \(snippet)",
                                   category: "Network", level: .error)
            throw APIError.decodingError(NSError(domain: "DispatcharrAPI",
                                                 code: -5,
                                                 userInfo: [NSLocalizedDescriptionKey: "Malformed recordings list"]))
        }
        return rawArray.compactMap { Recording(dict: $0) }
    }

    // MARK: - Helpers
    /// Builds the full request URL from the server's baseURL and a path
    /// like `/api/channels/groups/?page_size=1`. Uses URLComponents so
    /// non-default ports, IPv6 host literals, and pre-existing baseURL
    /// path components survive the join (the previous string-concat
    /// approach was correct for the common case but fragile around
    /// trailing slashes and userinfo). Treats anything after the first
    /// `?` in `path` as the query so the caller can keep the
    /// pre-encoded `?key=value&...` shape it ships with today.
    ///
    /// v1.6.20: pulled in alongside the auth-mode auto-detect work
    /// because one of the affected users runs Dispatcharr at
    /// `http://dispatchar.domain.com:9191`, port preservation is the
    /// kind of thing URLComponents handles correctly by definition,
    /// whereas `URL(string: a + b)` only happens to do so today.
    private func buildURL(path: String) throws -> URL {
        // Split path from any query string. We assume Dispatcharr
        // paths never carry a fragment (`#`) so we don't bother
        // splitting on that.
        let pathOnly: String
        let queryOnly: String?
        if let qIdx = path.firstIndex(of: "?") {
            pathOnly = String(path[..<qIdx])
            queryOnly = String(path[path.index(after: qIdx)...])
        } else {
            pathOnly = path
            queryOnly = nil
        }

        // Parse the baseURL into its parts (scheme, host, port, any
        // pre-existing path). Fall back to the legacy string-concat
        // path if URLComponents can't make sense of the input, keeps
        // us no worse than v1.6.19 for genuinely malformed URLs.
        guard var components = URLComponents(string: baseURL) else {
            guard let url = URL(string: baseURL + path) else { throw APIError.invalidURL }
            return url
        }

        // Strip a trailing `/` from baseURL's path so the join
        // doesn't produce `//api/...`. The empty case is fine
        // (`""` + `"/api/..."` = `"/api/..."`).
        var basePath = components.path
        if basePath.hasSuffix("/") { basePath = String(basePath.dropLast()) }
        let joined = basePath + (pathOnly.hasPrefix("/") ? pathOnly : "/" + pathOnly)
        components.path = joined
        // The path strings sprinkled through DispatcharrAPI carry
        // already-encoded queries (`?page_size=1`, `?ids=1,2`, etc.).
        // Round-tripping through `query` would re-percent-encode the
        // commas, so we set the percent-encoded form directly.
        components.percentEncodedQuery = queryOnly

        guard let url = components.url else { throw APIError.invalidURL }
        return url
    }

    private func validate(response: URLResponse) throws {
        try validate(response: response, data: nil)
    }

    /// Pulls DRF's `{"detail": "..."}` (or a short raw body) out of a 403
    /// so the user sees the server's actual reason instead of generic
    /// "check your API key" advice.
    static func forbiddenReason(from data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["detail", "error", "message"] {
                if let s = obj[key] as? String, !s.isEmpty { return String(s.prefix(200)) }
            }
        }
        guard let text = String(data: data.prefix(200), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.hasPrefix("<") else { return nil }
        return text
    }

    /// Like `validate(response:data:)`, but every non-2xx that is not an
    /// auth failure throws `DispatcharrHTTPFailure` carrying the status AND
    /// the server's own error text (`detail` / `error`), so Switch Stream
    /// and reorder can show both, worded identically to Android.
    private func validateKeepingReason(response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if (200...299).contains(http.statusCode) || http.statusCode == 401 {
            try validate(response: response, data: data)
            return
        }
        if http.statusCode == 404, let body = data,
           String(data: body, encoding: .utf8)?.contains("No User matches") == true {
            throw APIError.unauthorized
        }
        throw DispatcharrHTTPFailure(status: http.statusCode, reason: Self.forbiddenReason(from: data))
    }

    /// Body-aware validation: promotes Dispatcharr's auth-failure 404s
    /// ("No User matches the given query") to `.unauthorized` so callers
    /// can surface the correct "check your API key" message.
    private func validate(response: URLResponse, data: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        switch http.statusCode {
        case 200...299: break
        // 401 and 403 are DIFFERENT problems and used to collapse into
        // `.unauthorized`, which told a perfectly-authenticated user to
        // check their API key. 401 = we are not signed in. 403 = we are
        // signed in and this account may not do this (a permission tier,
        // or a per-user allowed_networks policy), so carry the server's
        // own reason and let the capability layer re-probe and explain.
        case 401: throw APIError.unauthorized
        case 403: throw APIError.forbidden(Self.forbiddenReason(from: data))
        case 404:
            // Dispatcharr returns HTTP 404 + {"detail":"No User matches…"} when
            // the API key doesn't exist in the database, this is an auth failure,
            // not a missing endpoint.
            if let body = data,
               let text = String(data: body, encoding: .utf8),
               text.contains("No User matches") {
                throw APIError.unauthorized
            }
            throw APIError.serverError(http.statusCode)
        default: throw APIError.serverError(http.statusCode)
        }
    }

    /// Global cap on concurrent in-flight DispatcharrAPI requests.
    ///
    /// **Why this exists.** v1.6.20 logs from a real Apple TV repro
    /// showed AerioTV firing channels + VOD movies + VOD series + EPG
    /// fetches in parallel during initial sync, each with their own
    /// pagination fanout. Against a Dispatcharr instance with a
    /// large library (3,640 channel groups, 1,574 VOD categories,
    /// 2,174 channels in the captured case), the resulting burst
    /// of concurrent HTTP requests overwhelmed the upstream
    /// uwsgi/Daphne worker pool, EPG prefetches timed out, the
    /// container locked up, and a force-restart was required.
    ///
    /// **Why 2 instead of 4.** A v1.6.21 follow-up test showed even
    /// a 4-concurrent cap could overwhelm a particularly fragile
    /// Dispatcharr 0.23.0 deployment serving a 351k-movie library.
    /// The XMLTV bulk fetch (24+ MB) ties up one worker for 30+
    /// seconds on its own; combined with 3-4 per-cell EPG prefetches
    /// at the same time, we'd routinely hit 4-5 simultaneous
    /// long-running requests, and the smallest worker-pool deployments
    /// (default uwsgi: 4 workers in some Docker images) wedged.
    /// Lowering to 2 gives the server breathing room without
    /// noticeably slowing sync on healthy servers (each phase is
    /// still effectively parallel-of-2, and individual endpoints
    /// dominate latency anyway). XMLTV is a separate code path
    /// outside this gate (`XMLTVParser` has its own URLSession),
    /// so peak in-flight is `cap + 1` = 3 simultaneous requests
    /// against the server during EPG phase.
    ///
    /// Global rather than per-host because the typical user has
    /// one Dispatcharr server. Users with multiple servers still
    /// share the cap, which is fine: total in-flight stays bounded
    /// regardless of how many servers are syncing simultaneously.
    private static let concurrencyGate = AsyncSemaphore(value: 2)

    /// Wraps the data fetch with DebugLogger timing, result logging,
    /// and the v1.6.21 concurrency gate. The gate cap (4 in-flight
    /// requests across all DispatcharrAPI instances) prevents the
    /// initial-sync request burst from overwhelming small Dispatcharr
    /// deployments. See `concurrencyGate` doc for the rationale.
    ///
    /// v1.6.10: routed through `HTTPRouter` so plain-HTTP requests
    /// against HSTS-preloaded TLDs (`.app`, `.dev`, etc.) bypass
    /// URLSession's HSTS layer via Network.framework. URLSession
    /// remains the path for HTTPS, IP literals, and non-preloaded
    /// TLDs.
    private func loggedData(for request: URLRequest,
                            recoverApiKey: Bool = true) async throws -> (Data, URLResponse) {
        await Self.concurrencyGate.wait()
        defer {
            // `defer` can't `await`, so signal in a fire-and-forget
            // task. Ordering doesn't matter for a counting semaphore.
            Task { await Self.concurrencyGate.signal() }
        }
        let method = request.httpMethod ?? "GET"
        let urlStr = request.url?.absoluteString ?? "<unknown>"
        let start  = Date()
        do {
            // v1.7.x: route through dataWithJWTRetry instead of
            // HTTPRouter.data directly. No-op for `.apiKey` and
            // `.bearer` auth modes; for `.jwtSession` it transparently
            // refreshes the JWT access token on 401 and replays the
            // request once. Every authed Dispatcharr API call lands
            // here (fetchAllPages, validate-and-decode wrappers,
            // recording playback resolution, VOD pagination), so this
            // single migration covers the entire surface.
            let result   = try await dataWithJWTRetry(for: request, recoverApiKey: recoverApiKey)
            let status   = (result.1 as? HTTPURLResponse)?.statusCode
            let duration = Date().timeIntervalSince(start)
            DebugLogger.shared.logNetwork(method: method, url: urlStr, statusCode: status,
                                          duration: duration, bytesReceived: result.0.count)
            return result
        } catch {
            let duration = Date().timeIntervalSince(start)
            DebugLogger.shared.logNetwork(method: method, url: urlStr, duration: duration, error: error)
            throw error
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try Self.jsonDecoder.decode(type, from: data)
        } catch {
            DebugLogger.shared.logDecodeError(type: String(describing: T.self), error: error,
                                              payloadSnippet: String(data: data, encoding: .utf8).map { String($0.prefix(200)) })
            throw APIError.decodingError(error)
        }
    }

    private func decodeDispatcharrServerInfo(from data: Data) throws -> DispatcharrServerInfo {
        let decoder = Self.jsonDecoder

        // Most common: { "version": "...", ... }
        if let direct = try? decoder.decode(DispatcharrServerInfo.self, from: data) {
            return direct
        }

        // Some deployments wrap responses: { "data": { ... } }
        struct Wrapper: Decodable { let data: DispatcharrServerInfo }
        if let wrapped = try? decoder.decode(Wrapper.self, from: data) {
            return wrapped.data
        }

        // Last resort: surface the body for debugging.
        let body = String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
        throw APIError.decodingError(NSError(
            domain: "DispatcharrAPI",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "Unrecognized /api/version/ response. Body: \(String(body.prefix(800)))"]
        ))
    }
}

// MARK: - AsyncSemaphore
/// Minimal counting semaphore for bounded async concurrency.
///
/// Used by `DispatcharrAPI.concurrencyGate` to cap concurrent
/// in-flight HTTP requests against Dispatcharr so initial-sync
/// fanout (channels + EPG + VOD movies + VOD series, each
/// paginated) doesn't overwhelm the upstream uwsgi/Daphne worker
/// pool of a self-hosted deployment. See the
/// `DispatcharrAPI.concurrencyGate` doc comment for the v1.6.21
/// real-world repro that motivated this gate.
///
/// Implementation notes:
///  - `actor` isolation guarantees `wait()` and `signal()` mutate
///    `available` and `waiters` race-free.
///  - `withCheckedContinuation` parks the calling Task without
///    blocking a thread; resumption goes through Swift Concurrency's
///    cooperative pool.
///  - Strict FIFO order on `waiters` so callers don't starve.
actor AsyncSemaphore {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        precondition(value > 0, "AsyncSemaphore initial value must be > 0")
        self.available = value
    }

    /// Blocks (asynchronously) until a slot is available, then takes it.
    /// Pair with a matching `signal()` to release the slot.
    func wait() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    /// Releases a slot. Resumes the oldest waiter if any are queued,
    /// otherwise increments the available count.
    func signal() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            available += 1
        }
    }
}

// MARK: - URLSession Redirect Delegate
/// Redirect handling for the Dispatcharr API sessions
/// (`DispatcharrAPI.session` and `bulkEPGSession`), which every API call
/// rides.
///
/// **Why this exists.** URLSession drops `Authorization` on every redirect
/// hop, the same host included (measured 2026-11-13), so a Dispatcharr
/// behind a reverse proxy that 301s `/api` to `/api/`, or http to https,
/// lost a Bearer token or the `ApiKey` header shape on the hop and answered
/// 401: the user saw "Dispatcharr rejected this request" with a valid key
/// (v1.6.20: three users on private deployments hit 401 on Test
/// Connection). URLSession also re-sends `X-API-Key` to any host a Location
/// names, which would hand the key to that host.
///
/// Each hop runs RedirectAuthPolicy, the rule every redirect-following path
/// in the app uses: the sign-in is copied back from `task.originalRequest`
/// on a hop to the same host and port (and on an http to https upgrade from
/// 80 to 443), a same-host http hop from an all-https chain is followed as
/// https with it, it is removed on a hop to another host or port or any
/// other https to http, and a hop that would carry a request body where the
/// sign-in may not go is not followed. Accept, Content-Type, and User-Agent
/// carry no secret and are restored on every hop, as before.
final class RedirectPreservingDelegate: NSObject, URLSessionTaskDelegate {

    private static let nonCredentialHeaders: [String] = [
        "Accept",
        "Content-Type",
        "User-Agent"
    ]

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let original = task.originalRequest
        guard var modified = RedirectAuthPolicy.redirect(request, previous: task.currentRequest, original: original) else {
            debugLog("DispatcharrAPI redirect: \(response.statusCode) to \(request.url?.host ?? "?") not followed: the request body would go where the sign-in may not")
            completionHandler(nil)
            return
        }
        if let original {
            for name in Self.nonCredentialHeaders {
                if let value = original.value(forHTTPHeaderField: name) {
                    modified.setValue(value, forHTTPHeaderField: name)
                }
            }
            #if DEBUG
            // One-line audit so a misbehaving reverse-proxy redirect
            // shows up in the debug log without needing a packet
            // capture. Note whether auth was preserved or stripped.
            let kept = RedirectAuthPolicy.carriesSignIn(modified, of: original)
            let from = original.url?.absoluteString ?? "<unknown>"
            let to   = modified.url?.absoluteString ?? "<unknown>"
            let authNote = kept ? "auth preserved (same host and port)" : "AUTH STRIPPED (other host or port, or https to http)"
            debugLog("DispatcharrAPI redirect: \(response.statusCode) \(from) -> \(to) (\(authNote))")
            #endif
        }
        completionHandler(modified)
    }
}

// MARK: - Dispatcharr Response Models
struct DispatcharrServerInfo: Decodable {
    let version: String?
    /// Optional human-friendly server name (key varies by backend/version).
    let serverName: String?
    /// v1.6.20: the auth header shape that successfully reached the API
    /// during `verifyConnection`. Persisted on the `ServerConnection`
    /// model so subsequent API calls and stream playback use the same
    /// shape without re-detecting on every cold start. `nil` means the
    /// caller didn't run discovery (e.g., decoding from a JSON body
    /// directly), in which case the caller should keep whatever was
    /// previously persisted.
    var discoveredAuthMode: DispatcharrAuthHeaderMode?

    enum CodingKeys: String, CodingKey {
        case version
        case serverName = "server_name"
        case name
    }

    init(version: String? = nil, serverName: String? = nil,
         discoveredAuthMode: DispatcharrAuthHeaderMode? = nil) {
        self.version = version
        self.serverName = serverName
        self.discoveredAuthMode = discoveredAuthMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try? c.decode(String.self, forKey: .version)
        // Prefer explicit server_name, fall back to name.
        serverName = (try? c.decode(String.self, forKey: .serverName)) ?? (try? c.decode(String.self, forKey: .name))
        discoveredAuthMode = nil
    }
}

extension KeyedDecodingContainer {
    /// The object, or the same object serialized into a JSON string: some
    /// Dispatcharr listings return `custom_properties` that way, which a
    /// plain `decode` dropped as nil (PR 92, OverSoft).
    func decodeObjectOrJSONString<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        if let value = try? decode(T.self, forKey: key) { return value }
        guard let text = try? decode(String.self, forKey: key),
              let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

// Generic DRF wrapper
struct DispatcharrResultsWrapper<T: Decodable>: Decodable {
    let results: [T]
    let next: String?
    let count: Int?
}

// Wrapper for endpoints that return {"data": [...]} (e.g. /api/epg/grid/)
struct DispatcharrDataWrapper<T: Decodable>: Decodable {
    let data: [T]
}

struct DispatcharrChannelSummary: Decodable, Identifiable {
    let id: Int
    let name: String
    let logoURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case logoURL = "logo_url"
    }
}

/// One row from `/api/epg/epgdata/`. Provides the bridge between
/// `Channel.epg_data_id` (FK integer on Channel) and the `tvg_id`
/// the bulk EPG grid keys programs by. v1.6.22: 25% of channels
/// on a real Dispatcharr instance have `Channel.tvg_id !=
/// EPGData.tvg_id` (EPGData is set at XMLTV ingest time, Channel is
/// user-configurable). Without this lookup, those channels miss
/// the bulk grid match and render as blank rows in the Live TV
/// guide. ECM (Enhanced Channel Manager) uses the same pattern.
struct DispatcharrEPGData: Decodable, Identifiable {
    let id: Int
    let tvgID: String
    let name: String
    let iconURL: String?
    let epgSource: Int?

    enum CodingKeys: String, CodingKey {
        case id, name
        case tvgID = "tvg_id"
        case iconURL = "icon_url"
        case epgSource = "epg_source"
    }
}

/// Current program for a channel as returned by `/api/epg/current-programs/` or `/api/epg/programs/`.
/// Schema: ProgramData, fields include tvg_id, title, start_time, end_time, channel, channel_name.
struct DispatcharrCurrentProgram: Decodable, Identifiable {
    var id: String { "\(tvgID ?? channel.map(String.init) ?? "?")-\(title)-\(startTime?.toDate()?.timeIntervalSince1970 ?? 0)" }

    /// Dispatcharr's server-side primary key for this `ProgramData`
    /// row. Required to call `/api/epg/programs/<id>/` for the rich
    /// detail (categories, rating, credits, icons) the bulk grid
    /// strips. v1.6.22 introduced this field; the synthetic `id`
    /// computed property above stays for backwards compat with any
    /// caller that needs a stable identity for diffing.
    let programID: Int?
    let tvgID: String?
    let channel: Int?        // Dispatcharr channel ID
    let channelName: String? // Channel display name (if returned)
    let title: String
    let description: String
    let subTitle: String
    let startTime: DispatcharrDateValue?
    let endTime: DispatcharrDateValue?

    // EPG badge metadata. On the wire in `/api/epg/grid/` and the
    // current/upcoming endpoints; older servers omit them, so all decode
    // with `decodeIfPresent` + false/nil fallbacks. `is_previously_shown`
    // is NOT in Dispatcharr's slim grid serializer today (only the
    // per-program detail carries it - apps/epg/serializers.py), which is
    // why REPEAT pills show via XC's XMLTV but not Direct Connect
    // (mikec79, Discord 2026-08-19). Decoded anyway so the pill lights
    // up the moment the server adds the field.
    let season: Int?
    let episode: Int?
    let isNew: Bool
    let isLiveBroadcast: Bool
    let isPremiere: Bool
    let isFinale: Bool
    let isRepeat: Bool
    /// Program art: top-level `icon`, else `custom_properties.icon`, else
    /// the first `custom_properties.images` entry. Dispatcharr dummy-EPG
    /// programs carry the poster only inside custom_properties
    /// (AerioTV-Android #132 parity). nil when none is present.
    let icon: String?

    enum CodingKeys: String, CodingKey {
        case icon
        case customProperties = "custom_properties"
        case programID = "id"
        case tvgID = "tvg_id"
        case channel
        case channelName = "channel_name"
        case title
        case description
        case subTitle = "sub_title"
        case startTime = "start_time"
        case endTime = "end_time"
        case season
        case episode
        case isNew = "is_new"
        case isLiveBroadcast = "is_live"
        case isPremiere = "is_premiere"
        case isFinale = "is_finale"
        case isRepeat = "is_previously_shown"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Server returns id as Int; some legacy/dummy entries use a
        // string ("dummy-custom-..."). Try Int first, fall back to
        // nil for non-numeric ids (the detail endpoint won't accept
        // them anyway, so we just skip enrichment for those).
        programID = try? c.decode(Int.self, forKey: .programID)
        tvgID = try? c.decode(String.self, forKey: .tvgID)
        channel = try? c.decode(Int.self, forKey: .channel)
        channelName = try? c.decode(String.self, forKey: .channelName)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        description = (try? c.decode(String.self, forKey: .description)) ?? ""
        subTitle = (try? c.decode(String.self, forKey: .subTitle)) ?? ""
        startTime = try? c.decode(DispatcharrDateValue.self, forKey: .startTime)
        endTime = try? c.decode(DispatcharrDateValue.self, forKey: .endTime)
        season = try? c.decodeIfPresent(Int.self, forKey: .season)
        episode = try? c.decodeIfPresent(Int.self, forKey: .episode)
        isNew = (try? c.decodeIfPresent(Bool.self, forKey: .isNew)) ?? false
        isLiveBroadcast = (try? c.decodeIfPresent(Bool.self, forKey: .isLiveBroadcast)) ?? false
        isPremiere = (try? c.decodeIfPresent(Bool.self, forKey: .isPremiere)) ?? false
        isFinale = (try? c.decodeIfPresent(Bool.self, forKey: .isFinale)) ?? false
        isRepeat = (try? c.decodeIfPresent(Bool.self, forKey: .isRepeat)) ?? false
        icon = DispatcharrProgramArtProps.resolve(
            topLevel: try? c.decodeIfPresent(String.self, forKey: .icon),
            props: c.decodeObjectOrJSONString(DispatcharrProgramArtProps.self, forKey: .customProperties))
    }
}

/// The artwork fields of a program's `custom_properties` (dummy EPG and
/// some XMLTV imports put the poster here instead of the top-level
/// `icon`). `images` is either a list of URL strings or of `{url: ...}`.
struct DispatcharrProgramArtProps: Decodable {
    let icon: String?
    let images: [String]

    private struct ImageEntry: Decodable { let url: String? }
    enum CodingKeys: String, CodingKey { case icon, images }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        if let strings = try? c.decode([String].self, forKey: .images) {
            images = strings
        } else if let entries = try? c.decode([ImageEntry].self, forKey: .images) {
            images = entries.compactMap { $0.url }
        } else if let one = try? c.decode(String.self, forKey: .images) {
            images = [one]
        } else {
            images = []
        }
    }

    /// First non-empty of: top-level icon, custom_properties.icon,
    /// custom_properties.images[0...].
    static func resolve(topLevel: String?, props: DispatcharrProgramArtProps?) -> String? {
        let candidates = [topLevel, props?.icon] + (props?.images.map { Optional($0) } ?? [])
        for c in candidates {
            if let t = c?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        }
        return nil
    }
}

/// Rich program data from `/api/epg/programs/<id>/`: the only REST
/// endpoint that returns the `categories` array, rating, credits,
/// and program artwork. v1.6.22 uses this for category enrichment
/// (Tint Channel Cards) on Dispatcharr-API mode, where the bulk
/// `/api/epg/grid/` deliberately strips category data via the
/// server's hand-rolled serializer (`apps/epg/api_views.py`'s
/// `EPGGridAPIView.get`). API-only path; no XMLTV stream involved.
struct DispatcharrProgramDetail: Decodable {
    let id: Int
    let categories: [String]
    let rating: String?
    /// Per-programme artwork the detail endpoint surfaces (the grid
    /// strips all of these). `icon` is the XMLTV `<programme><icon>`,
    /// `imageURL` the first of the XMLTV `<image>` list, `posterURL`
    /// the absolute Schedules-Direct poster proxy URL (SD sources
    /// only), and `tmdbID` the TMDB id when the server has one.
    let icon: String?
    let imageURL: String?
    let posterURL: String?
    let tmdbID: String?

    private struct ImageEntry: Decodable { let url: String? }

    /// Rerun flag - the detail endpoint DOES carry this today (unlike the
    /// bulk grid), so ProgramInfoView can badge REPEAT on Direct Connect
    /// (mikec79, Discord 2026-08-19).
    let isPreviouslyShown: Bool

    /// When the program first aired, or its year when that is all the feed
    /// has. nil when the feed carries neither.
    let firstAired: ProgramFirstAired?

    enum CodingKeys: String, CodingKey {
        case id, categories, rating
        case originalAirDate = "original_air_date"
        case productionDate = "production_date"
        case startTime = "start_time"
        case icon, images
        case customProperties = "custom_properties"
        case posterURL = "poster_url"
        case tmdbID = "tmdb_id"
        case isPreviouslyShown = "is_previously_shown"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        categories = (try? c.decode([String].self, forKey: .categories)) ?? []
        rating = try? c.decode(String.self, forKey: .rating)
        // Empty top-level icon falls back to custom_properties.icon /
        // .images (Dispatcharr dummy EPG, AerioTV-Android #132 parity).
        icon = DispatcharrProgramArtProps.resolve(
            topLevel: try? c.decode(String.self, forKey: .icon),
            props: c.decodeObjectOrJSONString(DispatcharrProgramArtProps.self, forKey: .customProperties))
        imageURL = (try? c.decode([ImageEntry].self, forKey: .images))?
            .compactMap { $0.url }.first
        posterURL = try? c.decode(String.self, forKey: .posterURL)
        isPreviouslyShown = (try? c.decodeIfPresent(Bool.self, forKey: .isPreviouslyShown)) ?? false
        firstAired = ProgramFirstAired(
            originalAirDate: try? c.decode(String.self, forKey: .originalAirDate),
            productionDate: try? c.decode(String.self, forKey: .productionDate),
            airingStart: (try? c.decode(DispatcharrDateValue.self, forKey: .startTime))?.toDate())
        // tmdb_id can be Int or String depending on source.
        if let s = try? c.decode(String.self, forKey: .tmdbID) {
            tmdbID = s
        } else if let i = try? c.decode(Int.self, forKey: .tmdbID) {
            tmdbID = String(i)
        } else {
            tmdbID = nil
        }
    }

    /// Best server-provided poster path/URL, preferring the SD proxy,
    /// then an XMLTV `<image>`, then the `<icon>`. nil when the
    /// programme carries no artwork (the TMDB-by-title fallback then
    /// applies, if enabled).
    var bestPosterString: String? {
        for candidate in [posterURL, imageURL, icon] {
            if let c = candidate, !c.isEmpty { return c }
        }
        return nil
    }
}

/// The original air date of a program, as precise as the feed allows.
enum ProgramFirstAired: Equatable {
    /// Midnight UTC of the calendar day the feed names.
    case day(Date)
    case year(Int)

    /// `originalAirDate` wins over `productionDate` (XMLTV `<date>`). Some
    /// feeds put the current airing's own day in `<date>`, which says nothing
    /// about when the program first aired, so that day is ignored.
    init?(originalAirDate: String?, productionDate: String?, airingStart: Date?) {
        if let raw = originalAirDate, let parsed = Self.parse(raw) {
            self = parsed
        } else if let raw = productionDate, let parsed = Self.parse(raw),
                  !parsed.isDay(ofAiring: airingStart) {
            self = parsed
        } else {
            return nil
        }
    }

    /// True when this day could be the airing's local calendar day. The feed's
    /// time zone is unknown, and a local day's midnight UTC is always within
    /// 36 hours of any moment in that day.
    private func isDay(ofAiring start: Date?) -> Bool {
        guard case .day(let day) = self, let start else { return false }
        return abs(start.timeIntervalSince(day)) < 36 * 3600
    }

    var title: String {
        switch self {
        case .day: return "First Aired"
        case .year: return "Year"
        }
    }

    var value: String {
        switch self {
        case .day(let date): return Self.dayFormatter.string(from: date)
        case .year(let year): return String(year)
        }
    }

    /// Reads the calendar day of an XMLTV ("19920406000000 +0000") or ISO
    /// ("1992-04-06") date, or just the year when there is no valid day
    /// ("1992", "199204"). The time and zone are ignored so the day never
    /// shifts with the viewer's time zone.
    private static func parse(_ raw: String) -> ProgramFirstAired? {
        let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .prefix { $0.isASCII && $0.isNumber }
        guard digits.count >= 4, let year = Int(digits.prefix(4)), year >= earliestYear else { return nil }
        if digits.count >= 8, let date = wireDayFormatter.date(from: String(digits.prefix(8))) {
            return .day(date)
        }
        return .year(year)
    }

    /// Older than any film, so an earlier year is feed junk ("1000").
    private static let earliestYear = 1800

    private static let wireDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd"
        return f
    }()

    /// UTC to match `wireDayFormatter`; the text follows the user's locale.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
}

enum DispatcharrDateValue: Decodable {
    case iso(String)
    case unix(Double)

    // Cached formatters, creating DateFormatter is expensive; reuse across all calls.
    // nonisolated(unsafe) required because ISO8601DateFormatter/DateFormatter are not Sendable in Swift 6.
    nonisolated(unsafe) private static let iso8601Formatter = ISO8601DateFormatter()
    private static let djangoMicrosFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX"
        return df
    }()
    private static let djangoFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return df
    }()

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self = .iso(s)
            return
        }
        if let d = try? container.decode(Double.self) {
            self = .unix(d)
            return
        }
        if let i = try? container.decode(Int.self) {
            self = .unix(Double(i))
            return
        }
        throw DecodingError.typeMismatch(
            DispatcharrDateValue.self,
            .init(codingPath: decoder.codingPath, debugDescription: "Unsupported date value")
        )
    }

    func toDate() -> Date? {
        switch self {
        case .unix(let ts):
            // Backend timestamps can be seconds or milliseconds.
            if ts > 2_000_000_000_000 { return Date(timeIntervalSince1970: ts / 1000.0) }
            return Date(timeIntervalSince1970: ts)
        case .iso(let s):
            // Fast path (Time Profiler on the Apple TV, 2026-09-03: 47% of
            // main-thread samples during a Movies scroll were here). The
            // default ISO8601DateFormatter rejects Dispatcharr's
            // microsecond timestamps, so EVERY parse fell through to the
            // ICU DateFormatter path. Pure arithmetic, no ICU.
            if let d = FastISO8601.parse(s) { return d }
            // Try RFC3339 / ISO8601
            if let d = Self.iso8601Formatter.date(from: s) { return d }
            // Fall back to common Django formats
            if let d = Self.djangoMicrosFormatter.date(from: s) { return d }
            return Self.djangoFormatter.date(from: s)
        }
    }
}

/// One EPG source from `/api/epg/sources/`. `sourceType` is "xmltv",
/// "schedules_direct", or "dummy"; only active xmltv sources with an
/// http(s) URL are fetchable by the app. `hasChannels` is a server-side
/// annotation (does any channel's EPGData point at this source); it is
/// optional because older Dispatcharr builds may not include it.
struct DispatcharrEPGSource: Decodable, Identifiable {
    let id: Int
    let name: String?
    let sourceType: String?
    let url: String?
    let isActive: Bool?
    let hasChannels: Bool?

    /// Time of this source's last successful refresh, as Dispatcharr sends it
    /// (kept as the raw string: it is only ever compared, never parsed). The
    /// grid cache fingerprints these so a re-ingested source invalidates the
    /// cached chunks without redownloading the whole window. `ProgramData`
    /// itself has no `updated_at`, and a refresh replaces a source's programs
    /// wholesale, so the source stamp is the only change signal the API gives.
    /// Optional: dummy sources never refresh and older builds may omit it.
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, url
        case sourceType = "source_type"
        case isActive = "is_active"
        case hasChannels = "has_channels"
        case updatedAt = "updated_at"
    }
}

struct DispatcharrChannel: Decodable, Identifiable {
    let id: Int
    let name: String

    /// Dispatcharr's channel number, normalised to a display-ready
    /// string. v1.7.x: stored as `String?` (was `Double?`) so ATSC
    /// over-the-air `major.minor` numbers like "2.1" / "5.1" survive
    /// the round trip from Dispatcharr's API into the channel-list
    /// UI.
    ///
    /// Why this had to change: Dispatcharr's underlying column is a
    /// decimal type, and Django REST Framework's `DecimalField`
    /// defaults to `coerce_to_string=True` so the field is serialized
    /// as a JSON string ("2.1"), not a JSON number. The old
    /// `decodeIfPresent(Double.self, …)` path either threw
    /// `typeMismatch` and dropped the channel (some builds) or
    /// silently fell through to `nil` (others), which downstream
    /// turned into the 1-based-index fallback in the channel-list
    /// builder. Field report from "the Moterator" (Discord
    /// 2026-05-11): "2.1 is 2, 2.2 is 3, 5.1 is 7" matched the
    /// fallback pattern exactly.
    ///
    /// The custom decoder accepts JSON Double, JSON Int, and JSON
    /// String in that order. Whole-number doubles ("11.0") get
    /// flattened to their integer string ("11") so existing
    /// integer-numbered lineups render unchanged. Empty / null /
    /// absent yields `nil` so callers fall through to their own
    /// fallback.
    let channelNumber: String?

    /// These are present in the channels payload you posted.
    /// Some Dispatcharr versions use `channel_group_id`, others use `channel_group`.
    let channelGroupID: Int?
    /// UUID used by Dispatcharr proxy endpoints (commonly treated as the channel UUID).
    /// The iOS app should prefer `/proxy/ts/channel/<uuid>/` so Dispatcharr can apply failover.
    let uuid: String?
    let logoID: Int?
    let streams: [Int]?
    let tvgID: String?

    /// Optional fields that may exist on some deployments / endpoints.
    let epgDataID: Int?
    /// Dispatcharr's server-computed *effective* EPG link. When the
    /// server auto-maps a channel to an EPGData record, this can
    /// diverge from the raw `epg_data_id` and is the more authoritative
    /// key for bridging `Channel → EPGData.tvg_id`. Absent on older
    /// servers, in which case callers fall back to `epgDataID`.
    /// Mirrors the AerioTV-Android EPG bridge.
    let effectiveEpgDataID: Int?

    /// Catch-up (timeshift) capability, rolled up server-side from the
    /// channel's provider streams (Dispatcharr dev, PR #1242): true when
    /// ANY active stream's XC provider reports tv_archive=1.
    let isCatchup: Bool
    /// Retention window in days, the MAX across the channel's catch-up
    /// streams (server caps at 30). 0 when not catch-up capable.
    let catchupDays: Int
    /// Radio channel (Dispatcharr dev, 2026-10-14): `effective_is_radio`
    /// is the flag after the channel-profile override; older builds of
    /// the dev branch send only `is_radio`. Absent = not radio.
    let isRadio: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case isRadioFlag = "is_radio"
        case effectiveIsRadio = "effective_is_radio"
        case channelNumber = "channel_number"
        case uuid
        case logoID = "logo_id"
        case streams
        case tvgID = "tvg_id"
        case epgDataID = "epg_data_id"
        case effectiveEpgDataID = "effective_epg_data_id"
        case isCatchup = "is_catchup"
        case catchupDays = "catchup_days"
        // jonzey231/AerioTV#97: Dispatcharr's ChannelSerializer sends the
        // raw provider columns next to effective_* fields that coalesce the
        // user's ChannelOverride over them (its M3U and XC outputs render
        // the effective values). Prefer effective_*, fall back to the raw
        // column when absent or null.
        case effectiveName = "effective_name"
        case effectiveChannelNumber = "effective_channel_number"
        case effectiveLogoID = "effective_logo_id"
        case effectiveChannelGroupID = "effective_channel_group_id"
        case effectiveTvgID = "effective_tvg_id"
        // channelGroupID handled in init(from:)
    }

    /// Accepts JSON Double, Int, or String for a channel number key.
    /// See the `channelNumber` doc comment for the rationale.
    private static func decodeChannelNumber(
        _ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
    ) -> String? {
        if let d = try? container.decodeIfPresent(Double.self, forKey: key) {
            return d.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(d)) : String(d)
        } else if let i = try? container.decodeIfPresent(Int.self, forKey: key) {
            return String(i)
        } else if let s = try? container.decodeIfPresent(String.self, forKey: key) {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func nonBlank(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        let rawName = try container.decode(String.self, forKey: .name)
        name = Self.nonBlank(try? container.decodeIfPresent(String.self, forKey: .effectiveName)) ?? rawName
        // v1.7.x: accept Double, Int, or String for channel_number.
        // See the `channelNumber` doc comment for the rationale.
        channelNumber = Self.decodeChannelNumber(container, .effectiveChannelNumber)
            ?? Self.decodeChannelNumber(container, .channelNumber)
        uuid = try container.decodeIfPresent(String.self, forKey: .uuid)
        // A channel with no effective logo keeps a nil logo id and the
        // name-text tile.
        logoID = try (try? container.decodeIfPresent(Int.self, forKey: .effectiveLogoID))
            ?? (try container.decodeIfPresent(Int.self, forKey: .logoID))
        streams = try container.decodeIfPresent([Int].self, forKey: .streams)
        tvgID = try Self.nonBlank(try? container.decodeIfPresent(String.self, forKey: .effectiveTvgID))
            ?? (try container.decodeIfPresent(String.self, forKey: .tvgID))
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .epgDataID) {
            epgDataID = intVal
        } else if let strVal = try? container.decodeIfPresent(String.self, forKey: .epgDataID) {
            epgDataID = Int(strVal)
        } else {
            epgDataID = nil
        }
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .effectiveEpgDataID) {
            effectiveEpgDataID = intVal
        } else if let strVal = try? container.decodeIfPresent(String.self, forKey: .effectiveEpgDataID) {
            effectiveEpgDataID = Int(strVal)
        } else {
            effectiveEpgDataID = nil
        }
        // Absent on pre-catch-up servers: default to not-capable. One
        // coalesce covers both throw and key-absent (try? flattens the
        // double optional).
        isCatchup = (try? container.decodeIfPresent(Bool.self, forKey: .isCatchup)) ?? false
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .catchupDays) {
            catchupDays = intVal
        } else if let strVal = try? container.decodeIfPresent(String.self, forKey: .catchupDays) {
            catchupDays = Int(strVal) ?? 0
        } else {
            catchupDays = 0
        }
        isRadio = (try? container.decodeIfPresent(Bool.self, forKey: .effectiveIsRadio))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .isRadioFlag))
            ?? false

        // Try both "channel_group_id" and "channel_group" keys
        enum ExtraKeys: String, CodingKey {
            case channelGroupID = "channel_group_id"
            case channelGroup   = "channel_group"
        }
        let extra = try decoder.container(keyedBy: ExtraKeys.self)
        channelGroupID = try (try? container.decodeIfPresent(Int.self, forKey: .effectiveChannelGroupID))
            ?? (try extra.decodeIfPresent(Int.self, forKey: .channelGroupID))
            ?? (try extra.decodeIfPresent(Int.self, forKey: .channelGroup))
    }

}

// MARK: - Switch Stream (Dispatcharr member streams)

/// One member stream of a Dispatcharr channel, from
/// `GET /api/channels/channels/{id}/streams/` (highest priority first).
/// `id` is the Stream pk POSTed to `change_stream`; `m3uAccount` is the
/// source M3U account id resolved to a name via `getM3UAccounts()`.
/// `streamStats` is `null` until Dispatcharr has probed that source, so
/// a never-played stream degrades to name + source only.
struct DispatcharrStream: Decodable, Identifiable {
    let id: Int
    let name: String?
    let m3uAccount: Int?
    let streamStats: StreamStats?

    enum CodingKeys: String, CodingKey {
        case id, name
        case m3uAccount = "m3u_account"
        case streamStats = "stream_stats"
    }

    /// Quality stats Dispatcharr reports for a probed stream. Numeric
    /// fields decode through `decodeStringOrNumber` because DRF can emit
    /// them as JSON strings or numbers; codecs/resolution use the existing
    /// flexible-string decode. All optional, any field can be absent.
    struct StreamStats: Decodable {
        let resolution: String?     // e.g. "1920x1080"
        let sourceFPS: String?      // number-or-string
        let videoCodec: String?     // e.g. "h264", "hevc"
        let outputBitrate: String?  // kbps, number-or-string
        let audioCodec: String?     // e.g. "aac", "ac3"

        enum CodingKeys: String, CodingKey {
            case resolution
            case sourceFPS = "source_fps"
            case videoCodec = "video_codec"
            case outputBitrate = "ffmpeg_output_bitrate"
            case audioCodec = "audio_codec"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            resolution = c.decodeFlexibleString(forKey: .resolution)
            sourceFPS = c.decodeStringOrNumber(forKey: .sourceFPS)
            videoCodec = c.decodeFlexibleString(forKey: .videoCodec)
            outputBitrate = c.decodeStringOrNumber(forKey: .outputBitrate)
            audioCodec = c.decodeFlexibleString(forKey: .audioCodec)
        }
    }
}

/// A Dispatcharr M3U source account from `GET /api/m3u/accounts/`. Used to
/// resolve a stream's `m3u_account` integer id to a display name (the
/// source label the Dispatcharr WebUI shows). Distinct from
/// `DispatcharrCategoryM3UAccount` (the VOD category->account join row).
struct DispatcharrM3UAccount: Decodable, Identifiable {
    let id: Int
    let name: String?
    /// Dispatcharr's built-in "custom" account (hand-added streams) is
    /// `locked`; it never carries VOD and is left out of provider filters.
    let locked: Bool?
    let isActive: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, locked
        case isActive = "is_active"
    }
}

/// Response of `POST /proxy/ts/change_stream/<uuid>`. We only need `url`
/// (the resolved upstream the server switched to) for the confirm gate.
struct DispatcharrChangeStreamResponse: Decodable {
    let url: String?
    /// True when the request landed on the channel's OWNER worker. Only the
    /// owner path rewrites the Redis `stream_id` the Dispatcharr Stats card
    /// reads (`channel_service.change_stream_url` → `_update_channel_metadata`);
    /// on a non-owner worker the switch still applies for playback but the
    /// Stats card stays stale. Sourced from `result['direct_update']` server-side.
    let owner: Bool?
}

/// Subset of `GET /proxy/ts/status/<uuid>`. `url` is the live upstream
/// (reliable across switches); `streamID` is the active stream pk (goes
/// stale on the event path, seed-only, never a confirm signal). Both
/// decode tolerantly (DRF may string-encode the id).
/// `/api/accounts/users/me/`, limited to the session-limit fields.
struct DispatcharrUserLimits: Decodable {
    let id: Int
    /// Concurrent streams this account may hold. 0 (or absent) means the
    /// server enforces no limit, so nothing can ever be "at the limit".
    let streamLimit: Int

    enum CodingKeys: String, CodingKey {
        case id
        case streamLimit = "stream_limit"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (c.decodeStringOrNumber(forKey: .id).flatMap { Int($0) }) ?? -1
        streamLimit = (c.decodeStringOrNumber(forKey: .streamLimit).flatMap { Int($0) }) ?? 0
    }
}

/// `/proxy/ts/status`: the live proxy's running channels and their
/// clients (apps/proxy/live_proxy/channel_status.py).
struct DispatcharrLiveProxyStatus: Decodable {
    struct Client: Decodable {
        /// Django user id of the client, as the proxy stored it (string
        /// in Redis, so it decodes either shape).
        let userID: String?
        /// Unix seconds the client connected.
        let connectedAt: Double?

        enum CodingKeys: String, CodingKey {
            case userID = "user_id"
            case connectedAt = "connected_at"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            userID = c.decodeStringOrNumber(forKey: .userID)
            connectedAt = c.decodeStringOrNumber(forKey: .connectedAt).flatMap { Double($0) }
        }
    }

    struct Channel: Decodable {
        let channelID: String?
        let channelName: String?
        let clients: [Client]

        enum CodingKeys: String, CodingKey {
            case channelID = "channel_id"
            case channelName = "channel_name"
            case clients
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            channelID = c.decodeFlexibleString(forKey: .channelID)
            channelName = c.decodeFlexibleString(forKey: .channelName)
            clients = (try? c.decode([Client].self, forKey: .clients)) ?? []
        }
    }

    let channels: [Channel]
}

struct DispatcharrChannelStatus: Decodable {
    let url: String?
    let streamID: Int?

    enum CodingKeys: String, CodingKey {
        case url
        case streamID = "stream_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.decodeFlexibleString(forKey: .url)
        if let s = c.decodeStringOrNumber(forKey: .streamID) {
            streamID = Int(s)
        } else {
            streamID = nil
        }
    }
}

// MARK: - Dispatcharr VOD

struct DispatcharrVODStreamOption: Decodable {
    let streamID: Int?
    let providerID: Int?

    enum CodingKeys: String, CodingKey {
        case streamID = "stream_id"
        case providerID = "provider_id"
    }
}

/// v1.8.17 VOD version switching: one `M3UMovieRelation` row from
/// `/api/vod/movies/<id>/providers/`, a single provider's copy of a
/// deduped movie. Only display-safe fields are decoded on purpose: the
/// raw payload nests the account's upstream credentials under
/// `m3u_account.profiles`, which must never be retained or logged.
struct DispatcharrVODProviderRelation: Decodable, Identifiable {
    let id: Int                       // relation pk
    let streamID: String?             // provider-side stream id (string in the wild)
    let containerExtension: String?
    let qualityInfo: QualityInfo?
    let account: Account

    struct Account: Decodable {
        let id: Int
        let name: String?

        enum CodingKeys: String, CodingKey {
            case id, name
        }
    }

    /// Server-computed quality summary. Every field is optional and the
    /// whole object is frequently null, fall back to containerExtension.
    struct QualityInfo: Decodable {
        let quality: String?
        let resolution: String?

        enum CodingKeys: String, CodingKey {
            case quality, resolution
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case streamID = "stream_id"
        case containerExtension = "container_extension"
        case qualityInfo = "quality_info"
        case account = "m3u_account"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        // stream_id arrives as a string in the wild but is an int in the
        // model; accept both.
        if let s = try? c.decodeIfPresent(String.self, forKey: .streamID) {
            streamID = s
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .streamID) {
            streamID = String(i)
        } else {
            streamID = nil
        }
        containerExtension = try? c.decodeIfPresent(String.self, forKey: .containerExtension)
        // quality_info is a server-computed summary whose shape has
        // drifted across Dispatcharr versions; never let it sink a row.
        qualityInfo = try? c.decodeIfPresent(QualityInfo.self, forKey: .qualityInfo)
        account = try c.decode(Account.self, forKey: .account)
    }

    /// Base picker label: account name plus the container, which is the only
    /// per-copy fact this endpoint reports. Everything about picture and
    /// sound comes from MEASURED stream data (see
    /// `DispatcharrVODProviderMedia`), never from the provider's own title:
    /// those titles are marketing text and routinely claim a quality the
    /// file does not deliver.
    var displayLabel: String {
        let name = account.name ?? "Source \(account.id)"
        if let ext = containerExtension, !ext.isEmpty {
            return "\(name) · \(ext.uppercased())"
        }
        return name
    }
}

/// v1.8.17: MEASURED stream properties for one provider copy, from
/// `/api/vod/movies/<id>/provider-info/?relation_id=<n>`. Dispatcharr relays
/// the upstream panel's own ffprobe output here, so these are the file's real
/// characteristics rather than the provider's advertised title.
///
/// Every field is optional on purpose: coverage varies per provider. Measured
/// on a live server, some copies report full video/audio streams, some report
/// only a bitrate, and some report nothing at all. Whatever is missing is
/// simply not shown - the picker never guesses.
struct DispatcharrVODProviderMedia: Decodable {
    let bitrateKbps: Int?
    let width: Int?
    let height: Int?
    let videoCodec: String?
    let audioCodec: String?
    let audioChannels: Int?

    private struct VideoStream: Decodable {
        let width: Int?
        let height: Int?
        let codecName: String?
        enum CodingKeys: String, CodingKey {
            case width, height
            case codecName = "codec_name"
        }
    }

    private struct AudioStream: Decodable {
        let codecName: String?
        let channels: Int?
        enum CodingKeys: String, CodingKey {
            case channels
            case codecName = "codec_name"
        }
    }

    enum CodingKeys: String, CodingKey {
        case bitrate, video, audio
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 0 is Dispatcharr's "unknown", not a real measurement.
        bitrateKbps = (try? c.decodeIfPresent(Int.self, forKey: .bitrate))?.flatMap { $0 > 0 ? $0 : nil }
        let video = (try? c.decodeIfPresent(VideoStream.self, forKey: .video)) ?? nil
        let audio = (try? c.decodeIfPresent(AudioStream.self, forKey: .audio)) ?? nil
        width = video?.width
        height = video?.height
        videoCodec = video?.codecName
        audioCodec = audio?.codecName
        audioChannels = audio?.channels
    }

    /// True when the server reported at least one real measurement.
    var hasAnyMeasurement: Bool {
        bitrateKbps != nil || width != nil || videoCodec != nil || audioCodec != nil
    }

    /// Measured descriptors, most significant first. Resolution comes from the
    /// actual frame size, so an upscaled "4K" file that is really 1920 wide
    /// reads as 1080p here.
    var descriptors: [String] {
        descriptors(mergedWith: nil)
    }

    /// Server measurements first, with any field the server left blank filled
    /// in from what the player measured on this device while playing that same
    /// copy. Both sources are real measurements, so they compose cleanly.
    func descriptors(mergedWith learned: VODLearnedStream?) -> [String] {
        var out: [String] = []
        if let res = VODStreamFormatting.resolutionLabel(width: width, height: height)
            ?? VODStreamFormatting.resolutionLabel(width: learned?.width, height: learned?.height) {
            out.append(res)
        }
        if let codec = VODStreamFormatting.videoCodecLabel(videoCodec)
            ?? VODStreamFormatting.videoCodecLabel(learned?.videoCodec) {
            out.append(codec)
        }
        if let audio = VODStreamFormatting.audioLabel(codec: audioCodec, channels: audioChannels)
            ?? VODStreamFormatting.audioLabel(codec: learned?.audioCodec, channels: learned?.audioChannels) {
            out.append(audio)
        }
        if let br = VODStreamFormatting.bitrateLabel(kbps: bitrateKbps) {
            out.append(br)
        }
        return out
    }

    /// Descriptors when the SERVER reported nothing for a copy but the player
    /// has measured it here. Same formatting, so the rows stay consistent.
    static func descriptorsForLearnedOnly(_ learned: VODLearnedStream?) -> [String] {
        guard let learned else { return [] }
        var out: [String] = []
        if let res = VODStreamFormatting.resolutionLabel(width: learned.width, height: learned.height) {
            out.append(res)
        }
        if let codec = VODStreamFormatting.videoCodecLabel(learned.videoCodec) {
            out.append(codec)
        }
        if let audio = VODStreamFormatting.audioLabel(codec: learned.audioCodec,
                                                      channels: learned.audioChannels) {
            out.append(audio)
        }
        return out
    }
}

// Dispatcharr embeds artwork as a nested "logo" object on every VOD item.
// url , full absolute URL (TMDB CDN or external); no auth required.
// cacheURL, proxied through this Dispatcharr instance; requires ApiKey auth.
struct DispatcharrVODLogo: Decodable {
    let url: String?
    let cacheURL: String?

    enum CodingKeys: String, CodingKey {
        case url
        case cacheURL = "cache_url"
    }
}

/// v1.6.12: lean view onto Dispatcharr's `custom_properties` JSON
/// blob. Dispatcharr stores TMDB-derived metadata (cast, director,
/// trailers, backdrops, dates, etc.) under arbitrary keys inside this
/// field on Movie / Series / Episode rows, see Dispatcharr's
/// `apps/vod/tasks.py` (`refresh_movie_advanced_data`,
/// `process_series_batch`). Only the keys we surface in the UI are
/// decoded here; the giant `detailed_info` / `movie_data` sub-dicts
/// are deliberately ignored to keep the per-item decode cheap when
/// the list endpoints return 25+ items at a time.
///
/// Fields are all `Optional` and decoded with `try?` so a malformed
/// or missing key never poisons the parent decode. Two fields
/// (`backdropPath`, `episodeRunTime`) accept either an array or a
/// scalar because Xtream-shaped payloads use both shapes
/// interchangeably depending on the upstream provider.
struct DispatcharrVODCustomProperties: Decodable {
    let youtubeTrailer: String?
    let trailer: String?
    let backdropPath: [String]?
    let posterPath: String?
    /// Comma-separated cast list, sometimes under `cast`, sometimes
    /// under `actors`. Whichever is non-nil, that's the one we keep.
    let cast: String?
    let director: String?
    /// Episode runtime in **minutes** when present.
    let episodeRunTime: Int?
    let firstAirDate: String?
    let lastAirDate: String?
    let releaseDate: String?
    let originalName: String?
    let country: String?
    let language: String?
    /// v1.6.16.x: per-episode TMDB still URL. Dispatcharr stores
    /// it under `custom_properties.movie_image` for episodes (a
    /// w185-sized still on `image.tmdb.org`). The same key is also
    /// surfaced by movie-provider-info; we add it here so the
    /// shared custom-properties decoder can populate it for both
    /// movie and episode contexts.
    let movieImage: String?
    /// v1.6.16.x: per-episode crew/director string. Dispatcharr
    /// stores the episode's director under `custom_properties.crew`
    /// (e.g. `"Philippe Triboit"`). Series-level `director` lives
    /// in the parent series's custom_properties, so this is the
    /// per-episode-specific value.
    let crew: String?

    /// v1.6.17, per-item category id (string in JSON, integer-shaped
    /// in practice, e.g. "1136"). The Series model has no top-level
    /// `category` field in Dispatcharr's schema; the only place a
    /// VOD item's category appears in the list response is here, in
    /// `custom_properties.category_id`. We use it to group items
    /// client-side after a single unfiltered fetch, see the rationale
    /// in `VODStore.loadMovies` / `loadSeries` for why we abandoned
    /// the documented `?category=` query parameter.
    let categoryID: String?

    enum CodingKeys: String, CodingKey {
        case youtubeTrailer = "youtube_trailer"
        case trailer
        case backdropPath = "backdrop_path"
        case posterPath   = "poster_path"
        case cast
        case actors
        case director
        case episodeRunTime = "episode_run_time"
        case firstAirDate   = "first_air_date"
        case lastAirDate    = "last_air_date"
        case releaseDate
        case originalName   = "original_name"
        case country
        case language
        case movieImage     = "movie_image"
        case crew
        case categoryID     = "category_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        youtubeTrailer = try? c.decode(String.self, forKey: .youtubeTrailer)
        trailer        = try? c.decode(String.self, forKey: .trailer)

        // backdrop_path: prefer array shape; tolerate scalar.
        if let arr = try? c.decode([String].self, forKey: .backdropPath) {
            backdropPath = arr.filter { !$0.isEmpty }
        } else if let single = try? c.decode(String.self, forKey: .backdropPath),
                  !single.isEmpty {
            backdropPath = [single]
        } else {
            backdropPath = nil
        }

        posterPath = try? c.decode(String.self, forKey: .posterPath)

        // Cast can come from either key; whichever is non-nil wins.
        // v0.26.0: cast / actors may now arrive as a JSON array (the
        // "no longer truncated to first name" fix), so decode either a
        // string or an array (joined) rather than dropping the array.
        cast = c.decodeFlexibleString(forKey: .cast) ?? c.decodeFlexibleString(forKey: .actors)

        director = c.decodeFlexibleString(forKey: .director)

        // episode_run_time: int or string, accept both.
        if let i = try? c.decode(Int.self, forKey: .episodeRunTime) {
            episodeRunTime = i
        } else if let s = try? c.decode(String.self, forKey: .episodeRunTime),
                  let parsed = Int(s) {
            episodeRunTime = parsed
        } else {
            episodeRunTime = nil
        }

        firstAirDate = try? c.decode(String.self, forKey: .firstAirDate)
        lastAirDate  = try? c.decode(String.self, forKey: .lastAirDate)
        releaseDate  = try? c.decode(String.self, forKey: .releaseDate)
        originalName = try? c.decode(String.self, forKey: .originalName)
        country      = try? c.decode(String.self, forKey: .country)
        language     = try? c.decode(String.self, forKey: .language)
        movieImage   = try? c.decode(String.self, forKey: .movieImage)
        // crew (per-episode director) may also arrive as an array.
        crew         = c.decodeFlexibleString(forKey: .crew)
        // category_id can come through as String ("1136") or Int (1136)
        // depending on the Dispatcharr version; normalise to String.
        if let s = try? c.decode(String.self, forKey: .categoryID) {
            categoryID = s
        } else if let i = try? c.decode(Int.self, forKey: .categoryID) {
            categoryID = String(i)
        } else {
            categoryID = nil
        }
    }
}

struct DispatcharrVODCategory: Decodable, Identifiable {
    let id: Int
    let name: String
    let categoryType: String   // "movie" or "series"
    /// Per-M3U-account enable state. Dispatcharr's `/api/vod/categories/`
    /// endpoint returns ALL categories discovered from the provider,
    /// including ones the user has toggled off in the M3U Group Filter
    /// admin UI. The `enabled` bit inside each `m3u_accounts[]` entry
    /// tells us whether this category was selected for ingest on that
    /// particular account. A category is considered "user-enabled"
    /// iff ANY of its `m3u_accounts[]` entries has `enabled == true`.
    /// Orphaned categories (empty `m3u_accounts[]`) have no ingest path
    /// and never carry content, so we treat them as disabled.
    let m3uAccounts: [DispatcharrCategoryM3UAccount]

    enum CodingKeys: String, CodingKey {
        case id, name
        case categoryType = "category_type"
        case m3uAccounts = "m3u_accounts"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        categoryType = try c.decode(String.self, forKey: .categoryType)
        // Missing / null → empty array. Old Dispatcharr builds may not
        // include the field at all.
        m3uAccounts = (try? c.decode([DispatcharrCategoryM3UAccount].self, forKey: .m3uAccounts)) ?? []
    }

    /// True when the user has this category enabled on at least one
    /// of their M3U accounts. The gate Aerio uses to hide categories
    /// that carry no ingested content.
    var isEnabledOnAnyAccount: Bool {
        m3uAccounts.contains { $0.enabled }
    }
}

/// Per-M3U-account link inside `DispatcharrVODCategory.m3u_accounts`.
/// `category` and `m3u_account` are the foreign-key ids on the join
/// row; `enabled` is the per-account M3U Group Filter toggle from the
/// Dispatcharr admin UI.
struct DispatcharrCategoryM3UAccount: Decodable {
    let category: Int
    let m3uAccount: Int
    let enabled: Bool

    enum CodingKeys: String, CodingKey {
        case category, enabled
        case m3uAccount = "m3u_account"
    }
}

struct DispatcharrVODMovie: Decodable, Identifiable {
    let id: Int
    let uuid: String
    let title: String
    let logo: DispatcharrVODLogo?
    let plot: String?
    let genre: String?
    let rating: String?
    let streams: [DispatcharrVODStreamOption]?

    // v1.6.12: TMDB-derived metadata. `tmdbID`/`imdbID` are typed
    // columns on the Dispatcharr Movie model; `year`/`durationSecs`
    // mirror columns it populates from the upstream Xtream payload.
    // `customProperties` is the JSON blob that holds everything else
    // (cast, director, backdrops, trailer key, dates).
    let year: Int?
    let durationSecs: Int?
    let tmdbID: String?
    let imdbID: String?
    let customProperties: DispatcharrVODCustomProperties?
    /// Movies tab (2026-09): row creation time when the server sends one
    /// (ISO 8601). Drives Recently Added; nil on builds that omit it.
    let createdAt: String?

    // posterURL is the logo's direct URL (no auth needed, TMDB CDN or similar).
    var posterURL: String? { logo?.url }

    enum CodingKeys: String, CodingKey {
        case id, uuid, title, name
        case logo
        case description, plot, overview
        case genre, rating, streams
        case year
        case durationSecs    = "duration_secs"
        case tmdbID          = "tmdb_id"
        case imdbID          = "imdb_id"
        case customProperties = "custom_properties"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = try? c.decode(Int.self, forKey: .id) {
            id = intID
        } else if let strID = try? c.decode(String.self, forKey: .id), let parsed = Int(strID) {
            id = parsed
        } else {
            id = 0
        }
        uuid   = (try? c.decode(String.self, forKey: .uuid)) ?? ""
        createdAt = try? c.decode(String.self, forKey: .createdAt)
        title  = (try? c.decode(String.self, forKey: .title)) ?? (try? c.decode(String.self, forKey: .name)) ?? ""
        logo   = try? c.decode(DispatcharrVODLogo.self, forKey: .logo)
        let p1 = try? c.decode(String.self, forKey: .plot)
        let p2 = try? c.decode(String.self, forKey: .overview)
        let p3 = try? c.decode(String.self, forKey: .description)
        plot   = p1 ?? p2 ?? p3
        genre  = try? c.decode(String.self, forKey: .genre)
        // String on the typed listings, a number on some listings (PR 92).
        if let r = try? c.decode(String.self, forKey: .rating) {
            rating = r
        } else if let d = try? c.decode(Double.self, forKey: .rating), d > 0 {
            rating = String(format: "%.1f", d)
        } else {
            rating = nil
        }
        streams = try? c.decode([DispatcharrVODStreamOption].self, forKey: .streams)

        // v1.6.12 additions, defensive decode so a stale Dispatcharr
        // build that omits any of these doesn't fail the whole row.
        year             = try? c.decode(Int.self, forKey: .year)
        durationSecs     = try? c.decode(Int.self, forKey: .durationSecs)
        tmdbID           = try? c.decode(String.self, forKey: .tmdbID)
        imdbID           = try? c.decode(String.self, forKey: .imdbID)
        customProperties = c.decodeObjectOrJSONString(DispatcharrVODCustomProperties.self,
                                                      forKey: .customProperties)
    }
}

struct DispatcharrVODSeries: Decodable, Identifiable {
    let id: Int
    let uuid: String
    let name: String
    let logo: DispatcharrVODLogo?
    let plot: String?
    let genre: String?
    let rating: String?

    // v1.6.12: TMDB-derived metadata mirrored from
    // `apps/vod/models.py.Series`. Series doesn't have
    // `duration_secs` (per-episode runtime is tracked elsewhere),
    // but `episodeRunTime` lives in `customProperties`.
    let year: Int?
    let tmdbID: String?
    let imdbID: String?
    let customProperties: DispatcharrVODCustomProperties?
    /// Ingest time (Recently Added on the TV Shows tab).
    let createdAt: String?

    var posterURL: String? { logo?.url }

    enum CodingKeys: String, CodingKey {
        case id, uuid, name, title
        case logo
        case description, plot, overview
        case genre, rating
        case year
        case tmdbID = "tmdb_id"
        case imdbID = "imdb_id"
        case customProperties = "custom_properties"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = try? c.decode(Int.self, forKey: .id) {
            id = intID
        } else if let strID = try? c.decode(String.self, forKey: .id), let parsed = Int(strID) {
            id = parsed
        } else {
            id = 0
        }
        uuid   = (try? c.decode(String.self, forKey: .uuid)) ?? ""
        name   = (try? c.decode(String.self, forKey: .name)) ?? (try? c.decode(String.self, forKey: .title)) ?? ""
        logo   = try? c.decode(DispatcharrVODLogo.self, forKey: .logo)
        let p1 = try? c.decode(String.self, forKey: .plot)
        let p2 = try? c.decode(String.self, forKey: .overview)
        let p3 = try? c.decode(String.self, forKey: .description)
        plot   = p1 ?? p2 ?? p3
        genre  = try? c.decode(String.self, forKey: .genre)
        // String on the typed listings, a number on some listings (PR 92).
        if let r = try? c.decode(String.self, forKey: .rating) {
            rating = r
        } else if let d = try? c.decode(Double.self, forKey: .rating), d > 0 {
            rating = String(format: "%.1f", d)
        } else {
            rating = nil
        }

        year             = try? c.decode(Int.self, forKey: .year)
        tmdbID           = try? c.decode(String.self, forKey: .tmdbID)
        imdbID           = try? c.decode(String.self, forKey: .imdbID)
        customProperties = c.decodeObjectOrJSONString(DispatcharrVODCustomProperties.self,
                                                      forKey: .customProperties)
        createdAt = try? c.decode(String.self, forKey: .createdAt)
    }
}

/// v1.6.12: response shape for `/api/vod/movies/<id>/provider-info/`.
/// Unlike the list endpoint (which returns slim typed columns and a
/// possibly-null `custom_properties`), this action flattens the
/// per-relation `detailed_info` blob plus the per-movie
/// `custom_properties` plus the typed columns into a single dict,
/// see Dispatcharr's `apps/vod/api_views.py` `MovieViewSet.provider_info`.
///
/// All fields are `Optional` and decoded with `try?` so an
/// older/leaner Dispatcharr build that omits any of them doesn't
/// fail the whole decode. `backdropPath` and `rating` accept either
/// scalar or array/string-vs-int because the upstream Xtream
/// providers send both shapes interchangeably.
struct DispatcharrVODMovieProviderInfo: Decodable {
    let description: String?
    let plot: String?
    let year: Int?
    let releaseDate: String?
    let genre: String?
    let director: String?
    let actors: String?
    let country: String?
    let rating: String?
    let tmdbID: String?
    let imdbID: String?
    let youtubeTrailer: String?
    let durationSecs: Int?
    let age: String?
    let backdropPath: [String]?
    let cover: String?
    let coverBig: String?
    let movieImage: String?

    enum CodingKeys: String, CodingKey {
        case description, plot, year, genre, director, actors, country, age, cover
        case releaseDate     = "release_date"
        case rating
        case tmdbID          = "tmdb_id"
        case imdbID          = "imdb_id"
        case youtubeTrailer  = "youtube_trailer"
        case durationSecs    = "duration_secs"
        case backdropPath    = "backdrop_path"
        case coverBig        = "cover_big"
        case movieImage      = "movie_image"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        description    = try? c.decode(String.self, forKey: .description)
        plot           = try? c.decode(String.self, forKey: .plot)
        year           = try? c.decode(Int.self, forKey: .year)
        releaseDate    = try? c.decode(String.self, forKey: .releaseDate)
        genre          = try? c.decode(String.self, forKey: .genre)
        // v0.26.0: director/actors may arrive as arrays (joined).
        director       = c.decodeFlexibleString(forKey: .director)
        actors         = c.decodeFlexibleString(forKey: .actors)
        country        = try? c.decode(String.self, forKey: .country)

        // rating: Dispatcharr can send either "7.5" (string) or 7.5
        // (number). The serializer falls back to `0` when nothing is
        // set, which we treat as nil here so the UI's
        // empty-rating skip logic still works.
        if let s = try? c.decode(String.self, forKey: .rating) {
            rating = s
        } else if let d = try? c.decode(Double.self, forKey: .rating), d > 0 {
            rating = String(d)
        } else {
            rating = nil
        }

        tmdbID         = try? c.decode(String.self, forKey: .tmdbID)
        imdbID         = try? c.decode(String.self, forKey: .imdbID)
        youtubeTrailer = try? c.decode(String.self, forKey: .youtubeTrailer)
        durationSecs   = try? c.decode(Int.self, forKey: .durationSecs)
        age            = try? c.decode(String.self, forKey: .age)

        // backdrop_path: array shape preferred (Dispatcharr stores
        // them as lists); tolerate scalar in case an upstream provider
        // sends a single string.
        if let arr = try? c.decode([String].self, forKey: .backdropPath) {
            backdropPath = arr.filter { !$0.isEmpty }
        } else if let single = try? c.decode(String.self, forKey: .backdropPath),
                  !single.isEmpty {
            backdropPath = [single]
        } else {
            backdropPath = nil
        }

        cover     = try? c.decode(String.self, forKey: .cover)
        coverBig  = try? c.decode(String.self, forKey: .coverBig)
        movieImage = try? c.decode(String.self, forKey: .movieImage)
    }
}

/// v1.6.12: response shape for `/api/vod/series/<id>/provider-info/`.
/// Mirrors the movie provider-info action but keeps `custom_properties`
/// nested (Dispatcharr's `series_info()` endpoint doesn't flatten the
/// dict the way `MovieViewSet.provider_info` does, see
/// `apps/vod/api_views.py.SeriesViewSet.series_info`). The nested
/// blob carries the same TMDB-derived keys we already decode for
/// movies (cast, director, backdrop_path, youtube_trailer, country,
/// release dates), so we reuse `DispatcharrVODCustomProperties`
/// here.
///
/// Series typically populate `cast` (not `actors`) inside
/// `custom_properties` per Dispatcharr's `process_series_batch()`
/// in `tasks.py`. The shared decoder accepts either key, so this
/// is transparent.
struct DispatcharrVODSeriesProviderInfo: Decodable {
    let name: String?
    let description: String?
    let year: Int?
    let genre: String?
    let rating: String?
    let tmdbID: String?
    let imdbID: String?
    let cover: DispatcharrVODLogo?
    let customProperties: DispatcharrVODCustomProperties?
    /// Episodes provider-info carries as `{"<season>": [...]}`, flattened in
    /// season/episode order. Used when `/api/vod/episodes/` returns nothing
    /// (PR 92, OverSoft). nil when absent.
    let episodes: [DispatcharrVODEpisode]?

    enum CodingKeys: String, CodingKey {
        case name, description, year, genre, cover
        case rating
        case tmdbID = "tmdb_id"
        case imdbID = "imdb_id"
        case customProperties = "custom_properties"
        case episodes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name        = try? c.decode(String.self, forKey: .name)
        description = try? c.decode(String.self, forKey: .description)
        year        = try? c.decode(Int.self, forKey: .year)
        genre       = try? c.decode(String.self, forKey: .genre)
        // rating: same string-or-number tolerance as movie info.
        if let s = try? c.decode(String.self, forKey: .rating) {
            rating = s
        } else if let d = try? c.decode(Double.self, forKey: .rating), d > 0 {
            rating = String(d)
        } else {
            rating = nil
        }
        tmdbID           = try? c.decode(String.self, forKey: .tmdbID)
        imdbID           = try? c.decode(String.self, forKey: .imdbID)
        cover            = try? c.decode(DispatcharrVODLogo.self, forKey: .cover)
        customProperties = c.decodeObjectOrJSONString(DispatcharrVODCustomProperties.self,
                                                      forKey: .customProperties)
        if let bySeason = try? c.decode([String: [DispatcharrVODEpisode]].self, forKey: .episodes) {
            episodes = bySeason.values.flatMap { $0 }.sorted {
                ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0) < ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0)
            }
        } else {
            episodes = nil
        }
    }
}

struct DispatcharrVODEpisode: Decodable, Identifiable {
    let id: Int
    let uuid: String
    let title: String
    let seasonNumber: Int?
    let episodeNumber: Int?
    let plot: String?
    let streams: [DispatcharrVODStreamOption]?

    // v1.6.12: episode-specific TMDB columns + custom_properties.
    // The episode `customProperties` shape is leaner than movie's
    // (just `info`, `crew`, `movie_image`, `backdrop_path`,
    // `season_number`), we reuse the same struct because all of its
    // fields are optional and the keys we care about (backdrop) are
    // a superset.
    let airDate: String?
    let rating: String?
    let durationSecs: Int?
    let tmdbID: String?
    let imdbID: String?
    let customProperties: DispatcharrVODCustomProperties?

    enum CodingKeys: String, CodingKey {
        case id
        case uuid
        case title
        case name
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case plot
        case overview
        case description
        case streams
        case airDate          = "air_date"
        case rating
        case durationSecs     = "duration_secs"
        case tmdbID           = "tmdb_id"
        case imdbID           = "imdb_id"
        case customProperties = "custom_properties"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = try? c.decode(Int.self, forKey: .id) {
            id = intID
        } else if let strID = try? c.decode(String.self, forKey: .id), let parsed = Int(strID) {
            id = parsed
        } else {
            id = 0
        }
        uuid = (try? c.decode(String.self, forKey: .uuid)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? (try? c.decode(String.self, forKey: .name)) ?? ""
        seasonNumber = try? c.decode(Int.self, forKey: .seasonNumber)
        episodeNumber = try? c.decode(Int.self, forKey: .episodeNumber)
        // v1.6.16.x: real-API verification (Dispatcharr 0.7.x via
        // /api/vod/series/{id}/episodes/) showed the plot field is
        // sent as `description`, not `plot`/`overview`. The
        // existing fallback chain pre-1.6.16.x silently dropped
        // every episode plot. Adding `description` as the first
        // preference reflects the actual response shape; `plot`
        // and `overview` are kept as fallbacks for older or
        // forked Dispatcharr builds that may still emit them.
        plot = (try? c.decode(String.self, forKey: .description))
            ?? (try? c.decode(String.self, forKey: .plot))
            ?? (try? c.decode(String.self, forKey: .overview))
        // v1.6.16.x: Dispatcharr's actual response uses a `providers`
        // array, not `streams`, the field names match
        // `DispatcharrVODStreamOption` won't apply directly because
        // the wire shape nests differently (each provider object
        // has `id`, `episode`, `m3u_account`, no top-level
        // `stream_id`). API verification confirms the legacy
        // `streams` key never appears in current Dispatcharr
        // builds. We accept the nil here, `proxyEpisodeURL`
        // happily generates a working stream URL without
        // `preferredStreamID` (Dispatcharr picks the default
        // provider server-side). If a forked Dispatcharr build
        // still emits the legacy `streams` array this `try?`
        // path picks it up.
        streams = try? c.decode([DispatcharrVODStreamOption].self, forKey: .streams)

        airDate          = try? c.decode(String.self, forKey: .airDate)
        rating           = try? c.decode(String.self, forKey: .rating)
        durationSecs     = try? c.decode(Int.self, forKey: .durationSecs)
        tmdbID           = try? c.decode(String.self, forKey: .tmdbID)
        imdbID           = try? c.decode(String.self, forKey: .imdbID)
        customProperties = c.decodeObjectOrJSONString(DispatcharrVODCustomProperties.self,
                                                      forKey: .customProperties)
    }
}

struct DispatcharrChannelGroup: Decodable, Identifiable {
    let id: Int
    let name: String
    let channelCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, name
        case channelCount = "channel_count"
    }
}


// MARK: - Catch-up (timeshift) support

/// A resolved, playable catch-up request: the timeshift URL for the
/// programme plus everything the player needs to REBUILD that URL when the
/// user scrubs (the timeshift protocol's only random access is the start
/// time encoded in the URL path).
struct CatchupPlayback: Identifiable, Equatable, Sendable {
    let id = UUID()
    let url: URL
    /// IANA zone the panel parses the URL's start segment in
    /// (Dispatcharr = "UTC"; a raw XC panel advertises its own).
    let panelTimeZoneID: String
    let programStart: Date
    let programEnd: Date
    let title: String
    let headers: [String: String]
    /// Task #149: non-nil only on the NATIVE Dispatcharr sessions path
    /// (dev PR #1432). Seeks then re-mint a session at
    /// programmeStart+offset instead of rebuilding an XC wall-clock URL,
    /// and teardown revokes the session (frees the per-session provider
    /// slot ahead of its 10-minute idle TTL).
    var nativeChannelUUID: String? = nil
    /// API auth headers for native session mint/revoke calls (the
    /// playback URL itself needs none). Empty on the XC paths.
    var nativeAuthHeaders: [String: String] = [:]
    /// Channel id of the guide row this program aired on. Keys the
    /// catch-up resume position (CatchupResumeStore) with programStart.
    var channelID: String? = nil
    /// Program-relative start offset (ms) restored from
    /// CatchupResumeStore. nil = start at the beginning.
    var resumeOffsetMs: Int32? = nil
    /// GH Android#129: the playlist's Catch-Up Time Offset, in seconds,
    /// added to every REQUEST time (timeshift URL start, native session
    /// start) and never to `programStart`/`programEnd`, which stay the
    /// guide's times for positions, resume keys and display.
    var requestShiftSeconds: Double = 0

    var programDurationMs: Int32 {
        Int32(max(0, programEnd.timeIntervalSince(programStart)) * 1000)
    }
}

/// Catch-up resume positions (GH AerioTV-Android#116 parity). One
/// UserDefaults dictionary keyed "channelID|programStartEpoch" holding
/// [positionMs, savedAtEpoch]. Entries older than 7 days are pruned and
/// the map is capped at 200 (oldest dropped first). Playback auto-resumes
/// with no prompt, matching the VOD player (Continue Watching and the
/// player itself resume silently; the Resume / Play from Beginning choice
/// only exists as buttons on the VOD detail page, which catch-up has no
/// equivalent of).
enum CatchupResumeStore {
    static let defaultsKey = "catchup.resumePositions"
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    static let cap = 200
    /// Resume only beyond the first 60 s and before the last 2 minutes.
    static let minResumeMs: Int32 = 60_000
    static let endGuardMs: Int32 = 120_000

    private static func key(channelID: String, programStart: Date) -> String {
        "\(channelID)|\(Int64(programStart.timeIntervalSince1970))"
    }

    private static func load() -> [String: [Double]] {
        (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [Double]]) ?? [:]
    }

    private static func store(_ map: [String: [Double]]) {
        let now = Date().timeIntervalSince1970
        var pruned = map.filter { $0.value.count == 2 && now - $0.value[1] < maxAge }
        if pruned.count > cap {
            let keep = pruned.sorted { $0.value[1] > $1.value[1] }.prefix(cap).map(\.key)
            pruned = pruned.filter { keep.contains($0.key) }
        }
        UserDefaults.standard.set(pruned, forKey: defaultsKey)
    }

    /// Stored position when it is inside the resumable band, else nil.
    static func position(for pb: CatchupPlayback) -> Int32? {
        guard let cid = pb.channelID,
              let entry = load()[key(channelID: cid, programStart: pb.programStart)],
              entry.count == 2,
              Date().timeIntervalSince1970 - entry[1] < maxAge else { return nil }
        let ms = Int32(clamping: Int64(entry[0]))
        let dur = pb.programDurationMs
        guard ms > minResumeMs, dur <= 0 || ms < dur - endGuardMs else { return nil }
        return ms
    }

    /// Save on exit. A position at or past the last 2 minutes counts as
    /// reaching the end and clears the entry.
    static func save(_ pb: CatchupPlayback, positionMs: Int32) {
        guard let cid = pb.channelID else { return }
        var map = load()
        let k = key(channelID: cid, programStart: pb.programStart)
        let dur = pb.programDurationMs
        if dur > 0, positionMs >= dur - endGuardMs {
            map.removeValue(forKey: k)
            debugLog("[CATCHUP] resume cleared (reached end) \(pb.title)")
        } else if positionMs > 0 {
            if positionMs <= minResumeMs {
                // Stored, but position(for:) never resumes under the floor.
                debugLog("[CATCHUP] resume save dropped: pos=\(positionMs / 1000)s floor=\(minResumeMs / 1000)s id=\(k)")
            } else {
                debugLog("[CATCHUP] resume saved at \(positionMs / 1000)s \(pb.title)")
            }
            map[k] = [Double(positionMs), Date().timeIntervalSince1970]
        } else {
            return
        }
        store(map)
    }

    /// Stamps the channel id and the stored resume offset (if any) on a
    /// freshly resolved playback.
    static func prepare(_ pb: CatchupPlayback, channelID: String) -> CatchupPlayback {
        var out = pb
        out.channelID = channelID
        out.resumeOffsetMs = position(for: out)
        if let ms = out.resumeOffsetMs {
            debugLog("[CATCHUP] resuming at \(ms / 1000)s \(pb.title)")
        }
        return out
    }
}

enum CatchupError: LocalizedError {
    case notCatchup
    case missingXCPassword
    case unsupportedServer
    case badURL

    var errorDescription: String? {
        switch self {
        case .notCatchup:
            return "This channel has no catch-up archive."
        case .missingXCPassword:
            return "Catch-up needs an XC password on your Dispatcharr user. Ask an admin to set one under Users in Dispatcharr."
        case .unsupportedServer:
            return "Catch-up is available on Dispatcharr and Xtream Codes servers."
        case .badURL:
            return "Could not build a catch-up URL for this program."
        }
    }
}

extension PlaybackFailure {
    /// Body of the catch-up failure alert (channel list and guide). The
    /// app's own catch-up, rate-limit, and rejected-key sentences stay as
    /// they are; every other error (network, HTTP, decoding, anything that
    /// could echo a server body or host) reads as its PlaybackFailure
    /// sentence. The raw error stays in the debug log at the call site.
    static func catchupAlertMessage(_ error: Error) -> String {
        if let e = error as? CatchupError, let text = e.errorDescription { return text }
        var current: Error? = error
        var depth = 0
        while let e = current, depth < 8 {
            if let gate = e as? DispatcharrGateError, let text = gate.errorDescription { return text }
            if let final = e as? RateLimitedFinal, let text = final.errorDescription { return text }
            current = (e as NSError).userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        let category: PlaybackFailureCategory
        switch error as? APIError {
        case .unauthorized?: category = .accessDenied(status: 401)
        case .forbidden?: category = .accessDenied(status: 403)
        case .serverError(let code)? where (500...599).contains(code): category = .serverError(status: code)
        case .serverError?: category = .generic
        case .timeout?: category = .unreachable
        case .networkError(let inner)?: category = classify(error: inner)
        case .some: category = .generic
        case nil: category = classify(error: error)
        }
        return text(for: category, content: .channel).fullMessage
    }
}

/// Builds and resolves XC/Dispatcharr timeshift URLs. Mirrors the shipped
/// AerioTV-Android implementation (CatchupUrlBuilder + CatchupPlaybackResolver)
/// so the two platforms speak the identical protocol:
///
///   {base}/timeshift/{user}/{pass}/{durationMinutes}/{YYYY-MM-DD:HH-MM}/{streamID}.ts
///
/// THE FOOTGUN is the start segment: the panel parses it as wall-clock time
/// in ITS OWN timezone (server_info.timezone), NOT UTC and NOT device-local.
/// Dispatcharr pins its zone to UTC; a raw XC panel's zone is fetched from
/// the player_api handshake. Two device-verified Dispatcharr behaviors are
/// baked in: (1) never pre-resolve the 301 that appends ?session_id= (the
/// session is bound to the request that created it; a probe SPENDS it and
/// the player's real open 404s); (2) the response advertises an ESTIMATED
/// Content-Length, so the player must not trust it for end-seeks -- seeks
/// re-tune by rebuilding the URL instead.
@MainActor
enum CatchupSupport {

    /// GH Android#129: per-playlist Catch-Up Time Offset, in minutes
    /// (negative to positive, default 0). UserDefaults key
    /// `catchupTimeOffsetMinutes.<playlist UUID>`; Android mirrors it.
    nonisolated static func timeOffsetKey(serverID: UUID) -> String {
        "catchupTimeOffsetMinutes.\(serverID.uuidString)"
    }

    /// Allowed range for the offset picker, in minutes.
    nonisolated static let timeOffsetRange: ClosedRange<Int> = -180...180

    nonisolated static func timeOffsetMinutes(serverID: UUID) -> Int {
        let v = UserDefaults.standard.integer(forKey: timeOffsetKey(serverID: serverID))
        return min(max(v, timeOffsetRange.lowerBound), timeOffsetRange.upperBound)
    }

    /// Per-server-id memo of Dispatcharr XC credentials (username, xc_password).
    private static var xcCredsCache: [UUID: (String, String)] = [:]
    /// Per-server-id memo of the XC panel's advertised timezone.
    private static var panelTzCache: [UUID: String] = [:]
    /// Task #149: whether a Dispatcharr base supports the native catch-up
    /// sessions API (POST /api/catchup/sessions/, dev PR #1432). false is
    /// cached after a 404 so stable-tag servers pay the probe once per
    /// process; absent = not probed yet.
    private static var nativeSupportCache: [String: Bool] = [:]

    /// Forget the memoized XC credentials for one server.
    ///
    /// `xcCredsCache` holds the Django username plus that account's
    /// `custom_properties.xc_password`, both of which belong to the
    /// account the playlist was connected as. Editing the playlist to a
    /// DIFFERENT Dispatcharr user leaves this memo pointing at the old
    /// account for the rest of the process, so every catch-up playback
    /// keeps being attributed to (and limited by) the previous user.
    /// `ServerCredentialChange.commit` calls this. The panel timezone is
    /// dropped alongside it because it is read from the same handshake;
    /// `nativeSupportCache` is keyed by base URL and describes the
    /// SERVER, so it is left alone.
    static func invalidateCredentials(serverID: UUID) {
        xcCredsCache.removeValue(forKey: serverID)
        panelTzCache.removeValue(forKey: serverID)
    }

    /// Native session mint outcome. `.unsupported` = the endpoint 404ed
    /// (stable-tag server or unknown channel uuid) - fall back to XC.
    enum NativeMintResult: Sendable {
        case created(URL)
        case unsupported
        case error
    }

    /// Task #149: POST /api/catchup/sessions/ {channel_uuid, start}. The
    /// response's playback_url is server-relative and header-free (the
    /// session rides its query string); this returns it absolutized
    /// against `base`. `start` renders as ISO-8601 UTC seconds - one of
    /// the server's accepted shapes - and selects WHICH archived show
    /// (or programmeStart+offset for the floored-minute seek model).
    ///
    /// Task #183: `durationMinutes` is our guide's programme length. The
    /// server (dev 14bfd25d) prefers it over ITS EPG-derived duration and
    /// adds its own provider-lag buffer, so send the exact length - do not
    /// pre-pad. Older servers ignore unknown fields, so this is safe to
    /// send unconditionally.
    nonisolated static func mintNativeSession(base: String,
                                              authHeaders: [String: String],
                                              channelUUID: String,
                                              start: Date,
                                              durationMinutes: Int? = nil) async -> NativeMintResult {
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: "\(trimmedBase)/api/catchup/sessions/") else { return .error }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders { request.setValue(v, forHTTPHeaderField: k) }
        var body: [String: Any] = [
            "channel_uuid": channelUUID,
            "start": iso.string(from: start),
        ]
        if let minutes = durationMinutes, minutes >= 1 { body["duration"] = minutes }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await HTTPRouter.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .error }
        if status == 404 { return .unsupported }
        guard (200...299).contains(status),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let playbackPath = obj["playback_url"] as? String,
              let playbackURL = URL(string: trimmedBase + playbackPath) else {
            return .error
        }
        debugLog("[CATCHUP] native session minted host=\(playbackURL.host ?? "?") start=\(iso.string(from: start))")
        return .created(playbackURL)
    }

    /// Task #149: mint a fresh native session for a seek re-tune at
    /// programmeStart+offset. Base host is taken from the playback's
    /// CURRENT URL so LAN/WAN routing follows the original mint. nil on
    /// any failure (the caller keeps the current window playing).
    nonisolated static func remintNative(playback: CatchupPlayback,
                                         currentURL: URL,
                                         offsetSeconds: Double) async -> URL? {
        guard let uuid = playback.nativeChannelUUID,
              let scheme = currentURL.scheme, let host = currentURL.host else { return nil }
        let port = currentURL.port.map { ":\($0)" } ?? ""
        let base = "\(scheme)://\(host)\(port)"
        let start = playback.programStart.addingTimeInterval(max(0, offsetSeconds) + playback.requestShiftSeconds)
        // Task #183: window the re-minted session to the REMAINING length
        // (start is mid-programme). Full length would overshoot into the
        // next show by the seek offset; nil past the end lets the server
        // fall back to its default window.
        let remainingSecs = playback.programEnd.addingTimeInterval(playback.requestShiftSeconds).timeIntervalSince(start)
        let remainingMinutes = remainingSecs > 0 ? max(1, Int((remainingSecs / 60).rounded(.up))) : nil
        if case .created(let url) = await mintNativeSession(base: base,
                                                            authHeaders: playback.nativeAuthHeaders,
                                                            channelUUID: uuid,
                                                            start: start,
                                                            durationMinutes: remainingMinutes) {
            return url
        }
        return nil
    }

    /// Task #149: best-effort revoke of the session embedded in a native
    /// playback URL (frees the per-session provider slot ahead of the
    /// idle TTL). The route needs the TRAILING SLASH - Django
    /// redirects/404s without it. No-op on XC-shaped URLs.
    nonisolated static func revokeNative(playback: CatchupPlayback, currentURL: URL) {
        guard playback.nativeChannelUUID != nil,
              let scheme = currentURL.scheme, let host = currentURL.host,
              let comps = URLComponents(url: currentURL, resolvingAgainstBaseURL: false),
              let sessionID = comps.queryItems?.first(where: { $0.name == "session_id" })?.value,
              !sessionID.isEmpty else { return }
        let port = currentURL.port.map { ":\($0)" } ?? ""
        guard let url = URL(string: "\(scheme)://\(host)\(port)/api/catchup/sessions/\(sessionID)/") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        for (k, v) in playback.nativeAuthHeaders { request.setValue(v, forHTTPHeaderField: k) }
        Task { _ = try? await HTTPRouter.data(for: request) }
    }

    /// Task #183: report the local playhead / pause state for a native
    /// catch-up session (POST /api/catchup/sessions/<id>/position/, dev
    /// 6f62d807). Keeps the server's admin stats aligned with what the
    /// viewer actually sees after local pause/scrub AND refreshes the
    /// session's idle TTL - which protects a long-paused session from
    /// expiring. Does NOT seek the stream.
    ///
    /// Returns false ONLY when the endpoint is absent (404 - stable-tag
    /// server): the caller should stop reporting for this playback.
    /// Transient failures return true so reporting continues.
    nonisolated static func reportNativePosition(playback: CatchupPlayback,
                                                 currentURL: URL,
                                                 positionSecs: Double,
                                                 paused: Bool) async -> Bool {
        guard playback.nativeChannelUUID != nil,
              let scheme = currentURL.scheme, let host = currentURL.host,
              let comps = URLComponents(url: currentURL, resolvingAgainstBaseURL: false),
              let sessionID = comps.queryItems?.first(where: { $0.name == "session_id" })?.value,
              !sessionID.isEmpty else { return true }
        let port = currentURL.port.map { ":\($0)" } ?? ""
        // Trailing slash required - Django redirects/404s without it.
        guard let url = URL(string: "\(scheme)://\(host)\(port)/api/catchup/sessions/\(sessionID)/position/") else { return true }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in playback.nativeAuthHeaders { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "position_secs": max(0, positionSecs),
            "paused": paused,
        ])
        guard let (_, response) = try? await HTTPRouter.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return true }
        if status == 404 {
            debugLog("[CATCHUP] position endpoint absent (404) - disabling reports for this playback")
            return false
        }
        return true
    }

    /// Channel UUID from a Dispatcharr live proxy URL
    /// (/proxy/ts/stream/<uuid>); nil for any other shape.
    nonisolated static func dispatcharrChannelUUID(fromStreamURL url: URL?) -> String? {
        guard let str = url?.absoluteString,
              let r = str.range(of: "/proxy/ts/stream/") else { return nil }
        let tail = String(str[r.upperBound...])
        let uuid = tail.split(separator: "?").first.map(String.init)?
            .split(separator: "/").first.map(String.init)
        return (uuid?.isEmpty == false) ? uuid : nil
    }

    /// Render an epoch date in the panel's zone as the canonical XC start
    /// shape `YYYY-MM-DD:HH-MM` (iPlayTV / TiviMate colon-dash form).
    nonisolated static func formatStart(_ date: Date, panelTimeZoneID: String) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd:HH-mm"
        fmt.timeZone = TimeZone(identifier: panelTimeZoneID) ?? TimeZone(identifier: "UTC")
        return fmt.string(from: date)
    }

    /// Build the timeshift URL for the programme [start, end).
    nonisolated static func buildTimeshiftURL(base: String,
                                  username: String,
                                  password: String,
                                  streamID: String,
                                  programStart: Date,
                                  programEnd: Date,
                                  panelTimeZoneID: String) -> URL? {
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let durationMin = max(1, Int(ceil(programEnd.timeIntervalSince(programStart) / 60.0)))
        let start = formatStart(programStart, panelTimeZoneID: panelTimeZoneID)
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let user = username.addingPercentEncoding(withAllowedCharacters: allowed) ?? username
        let pass = password.addingPercentEncoding(withAllowedCharacters: allowed) ?? password
        return URL(string: "\(trimmedBase)/timeshift/\(user)/\(pass)/\(durationMin)/\(start)/\(streamID).ts")
    }

    /// Rebuild an existing timeshift URL to start `offsetSeconds` into the
    /// programme -- the scrub/seek primitive. Credentials, host, and stream
    /// id are reused verbatim; only the {durationMin}/{start} path segments
    /// are replaced. The start segment has MINUTE granularity, so callers
    /// floor the offset to the minute and seek the residual in-stream.
    nonisolated static func rebuildForOffset(url: URL,
                                 panelTimeZoneID: String,
                                 programStart: Date,
                                 programEnd: Date,
                                 offsetSeconds: Double,
                                 requestShiftSeconds: Double = 0) -> URL? {
        let str = url.absoluteString
        guard let regex = try? NSRegularExpression(
            pattern: "/timeshift/([^/]+)/([^/]+)/(\\d+)/([^/]+)/") else { return nil }
        let range = NSRange(str.startIndex..., in: str)
        guard let m = regex.firstMatch(in: str, range: range),
              let full = Range(m.range, in: str),
              let userR = Range(m.range(at: 1), in: str),
              let passR = Range(m.range(at: 2), in: str) else { return nil }
        // GH Android#129: the Catch-Up Time Offset moves the request window
        // as a whole, so start and end shift together.
        let newStartDate = programStart.addingTimeInterval(max(0, offsetSeconds) + requestShiftSeconds)
        let durationMin = max(1, Int(ceil(programEnd.addingTimeInterval(requestShiftSeconds).timeIntervalSince(newStartDate) / 60.0)))
        let start = formatStart(newStartDate, panelTimeZoneID: panelTimeZoneID)
        let replacement = "/timeshift/\(str[userR])/\(str[passR])/\(durationMin)/\(start)/"
        return URL(string: str.replacingCharacters(in: full, with: replacement))
    }

    /// Derive the Dispatcharr base (scheme://host:port) from a live proxy
    /// stream URL so catch-up follows the SAME LAN/WAN host the live stream
    /// resolved to. nil when the URL isn't a recognizable proxy URL.
    nonisolated static func dispatcharrBase(fromStreamURL url: URL?) -> String? {
        guard let str = url?.absoluteString, let r = str.range(of: "/proxy/") else { return nil }
        return String(str[..<r.lowerBound])
    }

    /// Resolve a past programme on a catch-up channel into a playable
    /// timeshift request for the given server. Throws CatchupError with a
    /// user-facing message on the known failure shapes.
    static func resolve(server: ServerConnection,
                        channel: ChannelDisplayItem,
                        programTitle: String,
                        programStart: Date,
                        programEnd: Date) async throws -> CatchupPlayback {
        guard channel.hasCatchup else { throw CatchupError.notCatchup }
        // GH Android#129: request times shift by the playlist's Catch-Up Time
        // Offset; the guide times (programStart/End) are kept as-is.
        let shiftMinutes = timeOffsetMinutes(serverID: server.id)
        let shift = TimeInterval(shiftMinutes * 60)
        let requestStart = programStart.addingTimeInterval(shift)
        let requestEnd = programEnd.addingTimeInterval(shift)
        if shiftMinutes != 0 {
            debugLog("[CATCHUP] time offset \(shiftMinutes) min applied to request times")
        }
        switch server.type {
        case .dispatcharrAPI:
            // A key held as rejected: nothing goes out (no session mint, no
            // /timeshift/ fallback on cached XC credentials); the caller shows
            // the "no longer accepts this playlist's API key" message.
            if DispatcharrRequestGate.shared.isKeyRejected(server.effectiveApiKey) {
                debugLog("[CATCHUP] not opened: this playlist's API key is held as rejected")
                throw DispatcharrGateError.keyRejected
            }
            // Task #149: prefer the native sessions API (normal auth on
            // the mint, header-free playback URL, per-session provider
            // slot, no xc_password dependency). One 404 marks the base
            // legacy for the process and we fall through to the XC
            // /timeshift/ path below - which also remains THE protocol
            // for genuine Xtream Codes servers (next case), forever.
            // The playlist's own address only: a channel URL still on an address
            // the playlist left (list not reloaded yet) mints at the current one,
            // so the key and the address come from one snapshot.
            let streamBase = dispatcharrBase(fromStreamURL: channel.streamURL)
            let nativeBase = streamBase.flatMap { server.isOwnAddress($0) ? $0 : nil } ?? server.effectiveBaseURL
            if let channelUUID = dispatcharrChannelUUID(fromStreamURL: channel.streamURL),
               nativeSupportCache[nativeBase] != false {
                let key = server.effectiveApiKey
                var authHeaders: [String: String] = [:]
                if !key.isEmpty {
                    authHeaders["X-API-Key"] = key
                    authHeaders["Authorization"] = "ApiKey \(key)"
                }
                let ua = server.effectiveUserAgent
                if !ua.isEmpty { authHeaders["User-Agent"] = ua }
                let programSecs = programEnd.timeIntervalSince(programStart)
                let programMinutes = programSecs > 0 ? max(1, Int((programSecs / 60).rounded())) : nil
                switch await mintNativeSession(base: nativeBase,
                                               authHeaders: authHeaders,
                                               channelUUID: channelUUID,
                                               start: requestStart,
                                               durationMinutes: programMinutes) {
                case .created(let playbackURL):
                    nativeSupportCache[nativeBase] = true
                    var headers: [String: String] = [:]
                    if !ua.isEmpty { headers["User-Agent"] = ua }
                    return CatchupPlayback(url: playbackURL,
                                           panelTimeZoneID: "UTC",
                                           programStart: programStart,
                                           programEnd: programEnd,
                                           title: programTitle,
                                           headers: headers,
                                           nativeChannelUUID: channelUUID,
                                           nativeAuthHeaders: authHeaders,
                                           requestShiftSeconds: shift)
                case .unsupported:
                    nativeSupportCache[nativeBase] = false
                case .error:
                    // Transient (5xx/transport): fall back to XC for THIS
                    // attempt without caching a verdict.
                    break
                }
            }
            // The /timeshift/ endpoint takes PATH-embedded XC creds only
            // (no JWT/ApiKey), readable by the authenticated user from
            // /api/accounts/users/me/. Memoized per server.
            let creds: (String, String)
            if let cached = xcCredsCache[server.id] {
                creds = cached
            } else {
                let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                         auth: .apiKey(server.effectiveApiKey),
                                         userAgent: server.effectiveUserAgent,
                                         authMode: server.dispatcharrHeaderMode,
                                         serverID: server.id,
                                         savedUsername: server.username.isEmpty ? nil : server.username)
                let user = try await api.fetchCurrentUser()
                guard let xcPass = user.xcPassword else { throw CatchupError.missingXCPassword }
                creds = (user.username, xcPass)
                xcCredsCache[server.id] = creds
            }
            // Follow the live stream's host (LAN/WAN-aware) when it is one of
            // the playlist's addresses now, as the native session does: this
            // URL carries the account's XC password in its path, and a
            // channel row saved before the playlist moved would hand it to
            // the old address.
            let base = streamBase.flatMap { server.isOwnAddress($0) ? $0 : nil } ?? server.effectiveBaseURL
            guard let streamID = channel.dispatcharrChannelID.map(String.init) ?? Optional(channel.id),
                  let url = buildTimeshiftURL(base: base,
                                              username: creds.0,
                                              password: creds.1,
                                              streamID: streamID,
                                              programStart: requestStart,
                                              programEnd: requestEnd,
                                              panelTimeZoneID: "UTC") else {
                throw CatchupError.badURL
            }
            var headers: [String: String] = [:]
            let ua = server.effectiveUserAgent
            if !ua.isEmpty { headers["User-Agent"] = ua }
            // Creds live in the URL path; log only the shape, never the URL.
            debugLog("[CATCHUP] resolved Dispatcharr timeshift host=\(url.host ?? "?") stream=\(streamID) start=\(formatStart(requestStart, panelTimeZoneID: "UTC")) durMin=\(Int(programEnd.timeIntervalSince(programStart) / 60))")
            return CatchupPlayback(url: url,
                                   panelTimeZoneID: "UTC",
                                   programStart: programStart,
                                   programEnd: programEnd,
                                   title: programTitle,
                                   headers: headers,
                                   requestShiftSeconds: shift)
        case .xtreamCodes:
            let tz: String
            if let cached = panelTzCache[server.id] {
                tz = cached
            } else {
                let api = XtreamCodesAPI(baseURL: server.effectiveBaseURL,
                                         username: server.username,
                                         password: server.effectivePassword)
                let info = try? await api.verifyConnection()
                tz = info?.serverInfo?.timezone ?? "UTC"
                // Memoize only a REAL answer: caching the UTC fallback
                // after one transient handshake failure poisoned every
                // later catch-up on a non-UTC panel for the whole run
                // (Android deliberately caches on success only).
                if info?.serverInfo?.timezone != nil {
                    panelTzCache[server.id] = tz
                }
            }
            guard let url = buildTimeshiftURL(base: server.effectiveBaseURL,
                                              username: server.username,
                                              password: server.effectivePassword,
                                              streamID: channel.id,
                                              programStart: requestStart,
                                              programEnd: requestEnd,
                                              panelTimeZoneID: tz) else {
                throw CatchupError.badURL
            }
            var headers: [String: String] = [:]
            let ua = server.effectiveUserAgent
            if !ua.isEmpty { headers["User-Agent"] = ua }
            // Creds live in the URL path; log only the shape, never the URL.
            debugLog("[CATCHUP] resolved XC timeshift host=\(url.host ?? "?") stream=\(channel.id) tz=\(tz) start=\(formatStart(requestStart, panelTimeZoneID: tz)) durMin=\(Int(programEnd.timeIntervalSince(programStart) / 60))")
            return CatchupPlayback(url: url,
                                   panelTimeZoneID: tz,
                                   programStart: programStart,
                                   programEnd: programEnd,
                                   title: programTitle,
                                   headers: headers,
                                   requestShiftSeconds: shift)
        default:
            throw CatchupError.unsupportedServer
        }
    }
}


// MARK: - Fast ISO 8601 (no ICU)

/// Parses `YYYY-MM-DD[T ]HH:MM[:SS[.fraction]][Z|+HH:MM|-HH:MM|+HHMM]`
/// with integer arithmetic (days-from-civil). Anything else returns nil
/// so callers can fall back to Foundation's formatters.
enum FastISO8601 {
    static func parse(_ s: String) -> Date? {
        let u = Array(s.utf8)
        var i = 0
        func digits(_ n: Int) -> Int? {
            guard i + n <= u.count else { return nil }
            var v = 0
            for k in 0..<n {
                let c = u[i + k]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            i += n
            return v
        }
        func expect(_ c: UInt8) -> Bool {
            guard i < u.count, u[i] == c else { return false }
            i += 1
            return true
        }
        guard let year = digits(4), expect(45), let month = digits(2), expect(45), let day = digits(2) else { return nil }
        guard i < u.count, u[i] == 84 || u[i] == 116 || u[i] == 32 else { return nil }  // T t space
        i += 1
        guard let hour = digits(2), expect(58), let minute = digits(2) else { return nil }
        var second = 0
        var fraction = 0.0
        if expect(58) {
            guard let sec = digits(2) else { return nil }
            second = sec
            if i < u.count, u[i] == 46 || u[i] == 44 {  // . or ,
                i += 1
                var scale = 0.1
                var any = false
                while i < u.count, u[i] >= 48, u[i] <= 57 {
                    fraction += Double(u[i] - 48) * scale
                    scale /= 10
                    i += 1
                    any = true
                }
                guard any else { return nil }
            }
        }
        var offset = 0
        if i < u.count {
            switch u[i] {
            case 90, 122:  // Z z
                i += 1
            case 43, 45:   // + -
                let sign = u[i] == 45 ? -1 : 1
                i += 1
                guard let oh = digits(2) else { return nil }
                var om = 0
                if expect(58) {
                    guard let m = digits(2) else { return nil }
                    om = m
                } else if let m = digits(2) {
                    om = m
                }
                offset = sign * (oh * 3600 + om * 60)
            default:
                return nil
            }
        }
        guard i == u.count else { return nil }
        guard (1...12).contains(month), (1...31).contains(day),
              hour < 24, minute < 60, second < 61 else { return nil }
        // Howard Hinnant's days_from_civil.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let secs = Double(days) * 86400 + Double(hour * 3600 + minute * 60 + second) + fraction - Double(offset)
        return Date(timeIntervalSince1970: secs)
    }
}

// MARK: - Quiet VOD background sweep support (Logan 2026-09-12)
//
// The VOD library now follows the EPG cache rule: the snapshot serves
// instantly at launch and the network sweep runs later, quietly, in the
// background. Two things the sweep needs that the foreground path does not:
//
//  1. A CHEAP CHANGE PROBE. One item per kind, newest first, so the sweep can
//     tell "the library moved" from "nothing changed" without walking pages.
//     `count` plus the newest `created_at` is enough: an add, a removal or a
//     re-ingest moves one of the two.
//  2. LOW-PRIORITY PAGE WALKS. Same paths and page size as the foreground
//     streams, but with `networkServiceType = .background` so the OS and the
//     server both treat the sweep as secondary to whatever is playing.
//
// Appended as an extension rather than folded into the existing members so the
// foreground path stays byte-identical.
extension DispatcharrAPI {

    /// What the change probe learned about one library kind.
    struct VODChangeProbe: Sendable, Equatable {
        /// Server-reported total for the kind (nil when the endpoint answers
        /// a bare array instead of a DRF page).
        let count: Int?
        /// `created_at` of the newest row, verbatim, so a stored value can be
        /// compared as a string without date-parsing ambiguity.
        let newestCreatedAt: String?
    }

    /// `GET /api/vod/movies/?page_size=1&ordering=-created_at`: the newest row
    /// plus the collection count, one tiny request.
    func probeVODMovies() async throws -> VODChangeProbe {
        let page: DispatcharrResultsWrapper<DispatcharrVODMovie> =
            try await vodProbePage(path: "/api/vod/movies/?page_size=1&ordering=-created_at")
        return VODChangeProbe(count: page.count, newestCreatedAt: page.results.first?.createdAt)
    }

    /// Series equivalent of `probeVODMovies`.
    func probeVODSeries() async throws -> VODChangeProbe {
        let page: DispatcharrResultsWrapper<DispatcharrVODSeries> =
            try await vodProbePage(path: "/api/vod/series/?page_size=1&ordering=-created_at")
        return VODChangeProbe(count: page.count, newestCreatedAt: page.results.first?.createdAt)
    }

    private func vodProbePage<T: Decodable>(path: String) async throws -> DispatcharrResultsWrapper<T> {
        var request = URLRequest(url: try buildURL(path: path))
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // Never let the probe compete with playback.
        request.networkServiceType = .background
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        return try Self.jsonDecoder.decode(DispatcharrResultsWrapper<T>.self, from: data)
    }

    /// Low-priority movie page walk for the background sweep. Same paths, page
    /// size and item cap semantics as `getVODMoviesStream`; the requests are
    /// marked background and the caller paces them.
    func getVODMoviesStreamLowPriority(category: String? = nil,
                                       itemCap: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODMovie], Error> {
        makeBackgroundPageStream(firstPath: Self.backgroundMoviesPath(category: category), itemCap: itemCap)
    }

    /// Series equivalent of `getVODMoviesStreamLowPriority`.
    func getVODSeriesStreamLowPriority(category: String? = nil,
                                       itemCap: Int? = nil) -> AsyncThrowingStream<[DispatcharrVODSeries], Error> {
        makeBackgroundPageStream(firstPath: Self.backgroundSeriesPath(category: category), itemCap: itemCap)
    }

    // MARK: - Resumable category page walk (GH #109 parity, 2026-09-16)
    //
    // The Android app removed its total VOD cap: every page the server
    // offers is stored, swept round-robin over the enabled categories with
    // saved positions so process death resumes instead of restarting. The
    // page streams above cannot express that (they own their own cursor and
    // never report the server's collection count), so the sweep drives this
    // explicit per-page fetch instead: give it a category and a 1-based page
    // number, get back the rows, the server's count for that filter, and
    // whether another page exists.

    /// One page of a resumable VOD category walk.
    struct VODPageResult<T: Decodable & Sendable>: Sendable {
        let items: [T]
        /// DRF `count` for this filter, i.e. what the server says the
        /// category holds in total. nil when the endpoint answered a bare
        /// array instead of a page.
        let serverCount: Int?
        /// True when DRF reported a `next` link, so the walk continues.
        let hasMore: Bool
    }

    func fetchVODMoviePage(category: String?, page: Int,
                           background: Bool) async throws -> VODPageResult<DispatcharrVODMovie> {
        try await fetchVODPage(path: Self.pagedVODPath(collection: "movies", type: "movie",
                                                       category: category, page: page),
                               background: background)
    }

    func fetchVODSeriesPage(category: String?, page: Int,
                            background: Bool) async throws -> VODPageResult<DispatcharrVODSeries> {
        try await fetchVODPage(path: Self.pagedVODPath(collection: "series", type: "series",
                                                       category: category, page: page),
                               background: background)
    }

    /// Same `name|type` category filter the stream paths use, plus DRF's
    /// explicit `page` so a saved position can be resumed directly.
    private static func pagedVODPath(collection: String, type: String,
                                     category: String?, page: Int) -> String {
        var path = "/api/vod/\(collection)/?page_size=100&page=\(max(1, page))"
        if let category, !category.isEmpty {
            let encoded = Self.categoryQueryValue(category, type: type)
            path += "&category=\(encoded)"
        }
        return path
    }

    private func fetchVODPage<T: Decodable & Sendable>(path: String,
                                                       background: Bool) async throws -> VODPageResult<T> {
        var request = URLRequest(url: try buildURL(path: path))
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // The sweep never competes with playback.
        if background { request.networkServiceType = .background }
        let (data, response) = try await loggedData(for: request)
        try validate(response: response, data: data)
        if let list = try? Self.jsonDecoder.decode([T].self, from: data) {
            return VODPageResult(items: list, serverCount: list.count, hasMore: false)
        }
        let wrapped = try Self.jsonDecoder.decode(DispatcharrResultsWrapper<T>.self, from: data)
        return VODPageResult(items: wrapped.results,
                             serverCount: wrapped.count,
                             hasMore: wrapped.next != nil && !wrapped.results.isEmpty)
    }

    /// Mirrors the private `moviesPath`: the `name|type` category filter
    /// Dispatcharr's MovieFilter matches on.
    private static func backgroundMoviesPath(category: String?) -> String {
        guard let category, !category.isEmpty else { return "/api/vod/movies/?page_size=100" }
        let encoded = Self.categoryQueryValue(category, type: "movie")
        return "/api/vod/movies/?page_size=100&category=\(encoded)"
    }

    private static func backgroundSeriesPath(category: String?) -> String {
        guard let category, !category.isEmpty else { return "/api/vod/series/?page_size=100" }
        let encoded = Self.categoryQueryValue(category, type: "series")
        return "/api/vod/series/?page_size=100&category=\(encoded)"
    }

    /// Page walk for the quiet sweep. Deliberately simpler than the foreground
    /// `makePageStream`: one failure ends the stream (the sweep is a backstop,
    /// the next gate retries), and every request is `.background` service type.
    /// The structured producer task is cancelled on stream termination, the
    /// same ownership rule the foreground stream uses.
    private func makeBackgroundPageStream<T: Decodable & Sendable>(
        firstPath: String,
        itemCap: Int? = nil
    ) -> AsyncThrowingStream<[T], Error> {
        AsyncThrowingStream { [self] continuation in
            let task = Task {
                let pageItemCap = itemCap ?? Self.vodPaginationItemCap
                guard var nextURL = try? buildURL(path: firstPath) else {
                    continuation.finish(throwing: APIError.invalidURL)
                    return
                }
                var totalYielded = 0
                while true {
                    if Task.isCancelled { continuation.finish(); return }
                    var request = URLRequest(url: nextURL)
                    headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                    request.networkServiceType = .background
                    do {
                        let (data, response) = try await loggedData(for: request)
                        try validate(response: response, data: data)
                        // Flat array (non-paginated response).
                        if let list = try? Self.jsonDecoder.decode([T].self, from: data) {
                            if !list.isEmpty { continuation.yield(list) }
                            continuation.finish(); return
                        }
                        let wrapped = try Self.jsonDecoder.decode(DispatcharrResultsWrapper<T>.self, from: data)
                        if !wrapped.results.isEmpty {
                            continuation.yield(wrapped.results)
                            totalYielded += wrapped.results.count
                        }
                        if totalYielded >= pageItemCap { continuation.finish(); return }
                        // Re-anchored like every page walk (nextPageURL);
                        // this one used to compare the host alone.
                        guard let url = nextPageURL(wrapped.next, after: nextURL) else {
                            continuation.finish(); return
                        }
                        nextURL = url
                    } catch {
                        continuation.finish(throwing: error); return
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Program detail with stale-id recovery (Android parity, 2026-10-12).
///
/// Teamarr regenerates its programs on every EPG run, so Dispatcharr hands
/// out new program ids each refresh and `/api/epg/programs/<old id>/`
/// answers 404 for rows cached with the old id. On a 404 the program is
/// re-resolved through `/api/epg/programs/?tvg_id=` (then `?channel=`) by
/// its start time; the new id is remembered so the next lookup is direct.
@MainActor
enum DispatcharrProgramDetailResolver {
    /// Old program id -> current id, for the session.
    private static var aliases: [Int: Int] = [:]

    static func currentID(_ pid: Int) -> Int { aliases[pid] ?? pid }

    enum Outcome {
        /// Detail loaded (possibly under a re-resolved id). `poster` is the
        /// best art: detail first, then the listing entry's icon.
        case found(detail: DispatcharrProgramDetail?, poster: String?)
        /// 404 and no listing entry starts at that time.
        case notFound
        /// Transport or server failure: do not cache, try again later.
        case failed
    }

    static func load(api: DispatcharrAPI, programID pid: Int, start: Date?,
                     channelID: String?, title: String) async -> Outcome {
        let id = currentID(pid)
        do {
            let detail = try await api.getProgramDetail(id: id)
            return .found(detail: detail, poster: detail.bestPosterString)
        } catch APIError.serverError(404) {
            guard let start else {
                debugLog("[PREVIEW-ART] program id \(id) 404, no start time to re-resolve (\(title))")
                return .notFound
            }
            let ch = channelID.flatMap { cid in ChannelStore.shared.channels.first { $0.id == cid } }
            // The channel's EPG keys: its tvg_id and (dummy EPG) its UUID.
            let keys = Set([ch?.tvgID, ch?.uuid].compactMap { $0?.lowercased() }.filter { !$0.isEmpty })
            func startsAtStart(_ d: Date?) -> Bool { d.map { abs($0.timeIntervalSince(start)) < 1 } ?? false }
            func strict(_ p: DispatcharrCurrentProgram) -> Bool {
                guard startsAtStart(p.startTime?.toDate()) else { return false }
                if let t = p.tvgID?.lowercased(), keys.contains(t) { return true }
                if let dc = ch?.dispatcharrChannelID, let pc = p.channel, pc == dc { return true }
                return false
            }
            var newID: Int?
            var listingIcon: String?
            var via = ""
            // 1. The guide's own cached programs for this channel: after an
            //    EPG refresh they already carry the fresh id.
            if let cid = channelID,
               let g = GuideStore.shared.programs[cid]?.first(where: {
                   startsAtStart($0.start) && $0.programID != nil && $0.programID != id
               }) {
                newID = g.programID
                listingIcon = g.posterURL
                via = "guide cache"
            }
            // 2. One windowed grid fetch, matched on tvg_id and start.
            if newID == nil, !keys.isEmpty || ch?.dispatcharrChannelID != nil {
                let t0 = Date()
                let grid = (try? await api.getEPGGrid(start: start.addingTimeInterval(-60),
                                                      end: start.addingTimeInterval(60))) ?? []
                if let m = grid.first(where: strict), let gid = m.programID, gid != id {
                    newID = gid; listingIcon = m.icon; via = "grid"
                }
                debugLog("[PREVIEW-ART] re-resolve grid: \(grid.count) rows in \(Int(Date().timeIntervalSince(t0) * 1000)) ms, match=\(newID.map(String.init) ?? "none")")
            }
            // 3. Last resort: the listing, strictly matched. Dispatcharr 0.32
            //    ignores ?tvg_id= and returns every channel's rows, so a
            //    start-time-only match picked other channels' programs.
            if newID == nil {
                var queries: [String] = []
                for tvg in [ch?.tvgID, ch?.uuid].compactMap({ $0 }).filter({ !$0.isEmpty }) {
                    queries.append("tvg_id=\(tvg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? tvg)")
                }
                if let dc = ch?.dispatcharrChannelID { queries.append("channel=\(dc)") }
                for q in queries {
                    let t0 = Date()
                    let rows = await api.programListingPage(query: q)
                    let tvgs = Set(rows.compactMap { $0.tvgID })
                    if tvgs.count > 1 {
                        debugLog("[PREVIEW-ART] listing ignored tvg_id filter (\(rows.count) rows, \(tvgs.count) tvg_ids)")
                    }
                    debugLog("[PREVIEW-ART] re-resolve \(q.prefix(60)): \(rows.count) rows in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                    if let m = rows.first(where: strict), let lid = m.programID, lid != id {
                        newID = lid; listingIcon = m.icon; via = "listing"
                        break
                    }
                }
            }
            guard let newID else {
                debugLog("[PREVIEW-ART] program id \(id) 404, no program on this channel at \(start) (\(title)); feed icon or nothing")
                return .notFound
            }
            debugLog("[PREVIEW-ART] re-resolved via \(via)")
            aliases[pid] = newID
            debugLog("[PREVIEW-ART] stale program id \(id) -> \(newID) (\(title))")
            let t0 = Date()
            let detail = try? await api.getProgramDetail(id: newID)
            debugLog("[PREVIEW-ART] detail for \(newID) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            return .found(detail: detail, poster: detail?.bestPosterString ?? listingIcon)
        } catch {
            debugLog("[PREVIEW-ART] program id \(id) detail failed: \(error.localizedDescription) (\(title)); not cached")
            return .failed
        }
    }
}

// MARK: - Dispatcharr Sync App Data access

extension DispatcharrAPI {
    /// The auth and content headers every Dispatcharr API call sends, for
    /// DispatcharrAppDataClient (Networking/DispatcharrAppDataClient.swift).
    var appDataHeaders: [String: String] { headers }

    /// `buildURL(path:)` for DispatcharrAppDataClient.
    func appDataURL(path: String) throws -> URL { try buildURL(path: path) }
}


/// Servers whose /api/epg/programs/search/ answered 404/405 this session.
enum NowAiringSearchSupport {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var unsupported = Set<String>()
    static func isUnsupported(_ base: String) -> Bool { lock.lock(); defer { lock.unlock() }; return unsupported.contains(base) }
    static func markUnsupported(_ base: String) { lock.lock(); unsupported.insert(base); lock.unlock() }
}

/// Pure parser for one page of /api/epg/programs/search/ (Android
/// NowAiringSearchParser): the DRF envelope {count, next, previous, results}
/// or a flat array. custom_properties may be null or lack categories.
enum NowAiringSearchParser {
    struct Row: Equatable { let categories: String; let isRepeat: Bool }
    struct Page { let rows: [Int: Row]; let hasNext: Bool }

    static func parse(_ data: Data) -> Page {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return Page(rows: [:], hasNext: false) }
        let rows: [Any]
        var hasNext = false
        if let arr = root as? [Any] {
            rows = arr
        } else if let obj = root as? [String: Any] {
            rows = obj["results"] as? [Any] ?? []
            if let n = obj["next"] as? String, !n.trimmingCharacters(in: .whitespaces).isEmpty { hasNext = true }
        } else {
            rows = []
        }
        var out: [Int: Row] = [:]
        for case let o as [String: Any] in rows {
            let id: Int? = (o["id"] as? Int) ?? (o["id"] as? String).flatMap { Int($0) }
            guard let id else { continue }
            let cp = o["custom_properties"] as? [String: Any]
            let cats = (cp?["categories"] as? [Any] ?? [])
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            out[id] = Row(categories: cats.joined(separator: ","), isRepeat: Self.truthy(cp?["previously_shown"]))
        }
        return Page(rows: out, hasNext: hasNext)
    }

    /// Dispatcharr's detail serializer: is_previously_shown = bool(custom_properties.previously_shown).
    /// The search serializer has no is_previously_shown, so the rerun flag is read the same way here.
    private static func truthy(_ v: Any?) -> Bool {
        switch v {
        case nil, is NSNull: return false
        case let b as Bool: return b
        case let n as NSNumber: return n.intValue != 0
        case let s as String: return !s.isEmpty
        case let a as [Any]: return !a.isEmpty
        case let d as [String: Any]: return !d.isEmpty
        default: return true
        }
    }
}

// MARK: - API key probes (rejected-key gate, 2026-11-09)

extension DispatcharrAPI {
    /// Outcome of an API key probe.
    enum KeyProbe: Equatable, Sendable {
        /// The key authenticated under this header shape.
        case accepted(DispatcharrAuthHeaderMode)
        /// Dispatcharr itself said the key is invalid, or every shape got 401/403.
        case rejected
        /// No answer that proves anything (network error, 5xx).
        case unknown
    }

    /// Logged single request for the probes below, so every request they
    /// make shows up in the debug log like any other API call.
    private func probeRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let start = Date()
        let urlStr = request.url?.absoluteString ?? "<unknown>"
        do {
            let result = try await HTTPRouter.data(for: request, using: session)
            DebugLogger.shared.logNetwork(method: request.httpMethod ?? "GET", url: urlStr,
                                          statusCode: (result.1 as? HTTPURLResponse)?.statusCode,
                                          duration: Date().timeIntervalSince(start),
                                          bytesReceived: result.0.count)
            return result
        } catch {
            DebugLogger.shared.logNetwork(method: request.httpMethod ?? "GET", url: urlStr,
                                          duration: Date().timeIntervalSince(start), error: error)
            throw error
        }
    }

    /// After a 401 on an API-key call: is the key itself good?
    /// /api/core/version/ is AllowAny on Dispatcharr, but an INVALID key is
    /// still authenticated and refused there (401 "Invalid API key"), while
    /// a missing key passes. A 2xx proves the key (in that header shape);
    /// a 401 naming the invalid key proves rejection on the first request,
    /// with no second or third shape. Other shapes run only when a 401/403
    /// does not come from Dispatcharr's key check (a reverse proxy). The
    /// playlist's recorded shape goes first, so a good key never flips the
    /// stored shape. A 429 propagates as `DispatcharrGateError.rateLimited`.
    func probeApiKeyShapes() async throws -> KeyProbe {
        guard case .apiKey = auth else { return .unknown }
        let url = try buildURL(path: "/api/core/version/")
        var modes: [DispatcharrAuthHeaderMode] = [authMode]
        for m in [DispatcharrAuthHeaderMode.xapikey, .both, .bearer] where !modes.contains(m) { modes.append(m) }
        var sawAuthFailure = false
        for mode in modes {
            var request = URLRequest(url: url, timeoutInterval: 15)
            headers(for: mode).forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await probeRequest(request)
            } catch let gate as DispatcharrGateError {
                if case .rateLimited = gate { throw gate }
                return .rejected
            } catch {
                return .unknown
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) { return .accepted(mode) }
            guard code == 401 || code == 403 else { return .unknown }
            sawAuthFailure = true
            if DispatcharrRequestGate.isDispatcharrInvalidKeyBody(String(decoding: data, as: UTF8.self)) {
                return .rejected
            }
        }
        return sawAuthFailure ? .rejected : .unknown
    }

    /// The held-key re-check: EXACTLY one request, /api/core/version/ in
    /// the playlist's recorded header shape, past the rejected-key gate.
    /// 2xx = accepted, 401/403 = rejected, anything else (network, 5xx, a
    /// 429, which also pauses the server) = unknown.
    func probeApiKeyOnce() async -> KeyProbe {
        guard case .apiKey = auth, let url = try? buildURL(path: "/api/core/version/") else { return .unknown }
        var request = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        DispatcharrHTTPGate.markKeyCheck(&request)
        guard let (_, response) = try? await probeRequest(request) else { return .unknown }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200...299: return .accepted(authMode)
        case 401, 403: return .rejected
        default: return .unknown
        }
    }

    /// "Set up another device" sender: one authenticated GET of
    /// /api/accounts/users/me/ (the lightest call that needs a valid key;
    /// already in the README path tables) with exactly the key about to be
    /// sent. Goes through the rejected-key gate: a key it already holds is
    /// `.rejected` with nothing sent. A 2xx lifts any hold on the key.
    func checkSetupKey() async -> SetupKeyCheck {
        guard case .apiKey(let key) = auth, let url = try? buildURL(path: "/api/accounts/users/me/") else {
            return .unknown(retryAfter: nil)
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        do {
            let (_, response) = try await probeRequest(request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200...299:
                DispatcharrRequestGate.shared.clearKey(key)
                return .accepted
            case 401, 403:
                return .rejected
            default:
                return .unknown(retryAfter: nil)
            }
        } catch DispatcharrGateError.keyRejected {
            return .rejected
        } catch DispatcharrGateError.rateLimited(let seconds, let reason) {
            return .unknown(retryAfter: seconds, reason: reason)
        } catch {
            return .unknown(retryAfter: nil)
        }
    }
}

import Foundation

// Naming one server's titles among several. Ported from the Android app
// (core/media/server/ServerRef.kt, TaggedSession.kt, core/media/state/ServerNaming.kt).

/// The kinds of media server the app can sign in to, with the name people see.
enum ServerKind: String, Sendable, Codable, CaseIterable {
    case plex = "Plex"
    case emby = "Emby"
    case jellyfin = "Jellyfin"

    var label: String { rawValue }

    /// What stored keys, tags and shared setup parts call it. Never changes.
    var id: String {
        switch self {
        case .plex: return "plex"
        case .emby: return "emby"
        case .jellyfin: return "jellyfin"
        }
    }

    /// The kinds with users of their own, each signed in to at an address.
    static let userKinds: [ServerKind] = [.emby, .jellyfin]

    /// The `ServerRef` tag of the titles of the server of this kind with the id `serverId`.
    func tag(_ serverId: String) -> String {
        self == .plex ? ServerRef.plexTag : "\(id)-" + serverId.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    /// The kind a tag belongs to; nil for a tag no kind claims.
    static func ofTag(_ tag: String) -> ServerKind? {
        tag == ServerRef.plexTag ? .plex : userKinds.first { tag.hasPrefix($0.id + "-") }
    }
}

/// One id for a server title across every server signed in on this device. A Plex title keeps the
/// server's own rating key, exactly as it was stored before a second server could be signed in, so
/// nothing stored for Plex moves. Any other server's title is "<tag>:<ratingKey>", the tag being
/// that session's `serverId` (for example "emby-<id>"), which never holds a colon.
///
/// Everything kept about a server title (library rows, links, Continue Watching, marks, held
/// reports) uses this "global key". A session only ever sees its own rating key.
enum ServerRef {
    /// The tag of the Plex server. One Plex server is signed in at a time.
    static let plexTag = "plex"
    private static let thumbPrefix = "ms-thumb:"

    static func global(tag: String, _ ratingKey: String) -> String {
        tag == plexTag ? ratingKey : "\(tag):\(ratingKey)"
    }

    /// The tag of the server a global key belongs to.
    static func tag(of key: String) -> String {
        key.firstIndex(of: ":").map { String(key[..<$0]) } ?? plexTag
    }

    /// The server's own rating key inside a global key.
    static func local(_ key: String) -> String {
        key.firstIndex(of: ":").map { String(key[key.index(after: $0)...]) } ?? key
    }

    /// The name of the server a global key belongs to, for its play buttons.
    static func label(of key: String) -> String { ServerKind.ofTag(tag(of: key))?.label ?? ServerNaming.several }

    /// A poster's server path with the server it is on. Plex's stay as they are.
    static func globalThumb(tag: String, _ thumb: String) -> String {
        tag == plexTag ? thumb : "\(thumbPrefix)\(tag):\(thumb)"
    }

    /// The server and its own path behind a poster reference.
    static func thumb(_ reference: String) -> (tag: String, path: String) {
        guard reference.hasPrefix(thumbPrefix) else { return (plexTag, reference) }
        let rest = String(reference.dropFirst(thumbPrefix.count))
        return (tag(of: rest), local(rest))
    }

    /// The order servers are offered in: by name, then by tag, so the same title always lists its
    /// servers the same way.
    static func tagPrecedes(_ a: String, _ b: String) -> Bool {
        let la = ServerKind.ofTag(a)?.label ?? a, lb = ServerKind.ofTag(b)?.label ?? b
        return la == lb ? a < b : la < lb
    }
}

/// The name the app gives "the media server" in badges and messages: the server's own name when one
/// is set up ("Plex", "Emby"), "Media Server" when several are. With none it stays "Plex", so a
/// Plex household and a new install read exactly as before. Play buttons name each title's own
/// server instead (`ServerRef.label`).
enum ServerNaming {
    static let several = "Media Server"

    private struct State {
        var kinds: Set<ServerKind> = []
        var requests: ServerKind?
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()

    private static func read() -> State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    static var name: String {
        let kinds = read().kinds
        if kinds.count > 1 { return several }
        return (kinds.first ?? .plex).label
    }

    /// Several servers are set up: wording that names one would be wrong.
    static var isSeveral: Bool { read().kinds.count > 1 }

    /// The server the request server adds titles to, when it has said, else `name`.
    static var requests: String { read().requests?.label ?? name }

    /// The request server has said which server it adds to, so request wording can name it.
    static var requestsNamed: Bool { read().requests != nil }

    /// Set from the servers set up now; called whenever that changes.
    static func setUp(_ kinds: [ServerKind], requests: ServerKind?) {
        lock.lock()
        defer { lock.unlock() }
        state = State(kinds: Set(kinds), requests: requests)
    }
}

/// A session as the rest of the app sees it: every title key and poster going in or coming out is a
/// `ServerRef` one, so callers never mix one server's keys with another's. `inner` only ever sees
/// its own. For Plex the two are the same, so nothing about Plex changes.
struct TaggedSession: MediaServerSession {
    let inner: any MediaServerSession
    /// The `ServerRef` tag of this server's titles.
    let tag: String

    init(_ inner: any MediaServerSession) {
        self.inner = inner
        tag = inner.kind == .plex ? ServerRef.plexTag : inner.serverId
    }

    private func global(_ item: ServerItem) -> ServerItem {
        var out = item
        out.ratingKey = ServerRef.global(tag: tag, item.ratingKey)
        out.showKey = item.showKey.map { ServerRef.global(tag: tag, $0) }
        out.thumb = item.thumb.map { ServerRef.globalThumb(tag: tag, $0) }
        out.showThumb = item.showThumb.map { ServerRef.globalThumb(tag: tag, $0) }
        return out
    }

    private func global(_ items: [ServerItem]?) -> [ServerItem]? {
        tag == ServerRef.plexTag ? items : items?.map { global($0) }
    }

    var kind: ServerKind { inner.kind }
    var serverId: String { inner.serverId }
    var libraryKeys: [String]? { inner.libraryKeys }
    var route: ServerRoute { inner.route }
    var serverHasPass: Bool { inner.serverHasPass }
    var baseURL: String { inner.baseURL }
    var playbackHeaders: [String: String] { inner.playbackHeaders }

    func libraries() async -> [ServerLibrary]? { await inner.libraries() }
    func libraryPage(_ key: String, start: Int, size: Int) async -> ServerPage? {
        guard let page = await inner.libraryPage(key, start: start, size: size) else { return nil }
        return ServerPage(items: global(page.items) ?? [], totalSize: page.totalSize)
    }
    func item(_ ratingKey: String) async -> ServerItem? {
        await inner.item(ServerRef.local(ratingKey)).map { global($0) }
    }
    func episodes(showKey: String) async -> [ServerItem]? {
        global(await inner.episodes(showKey: ServerRef.local(showKey)))
    }
    func onDeck() async -> [ServerItem]? { global(await inner.onDeck()) }
    func recentlyAdded(libraryKey: String) async -> [ServerItem]? {
        global(await inner.recentlyAdded(libraryKey: libraryKey))
    }
    func recentEpisodes(libraryKey: String) async -> [ServerItem]? {
        global(await inner.recentEpisodes(libraryKey: libraryKey))
    }
    func introMarker(_ ratingKey: String) async -> IntroMarker? { await inner.introMarker(ServerRef.local(ratingKey)) }
    func timeline(_ ratingKey: String, state: String, positionMs: Int64, durationMs: Int64) async -> Bool {
        await inner.timeline(ServerRef.local(ratingKey), state: state, positionMs: positionMs, durationMs: durationMs)
    }
    func markWatched(_ ratingKey: String, watched: Bool) async -> Bool {
        await inner.markWatched(ServerRef.local(ratingKey), watched: watched)
    }
    func favorites() async -> [ServerItem]? { global(await inner.favorites()) }
    func setFavorite(_ ratingKey: String, on: Bool) async -> Bool {
        await inner.setFavorite(ServerRef.local(ratingKey), on: on)
    }

    func playbackURL(partKey: String) -> URL? { inner.playbackURL(partKey: partKey) }
    func transcodeURL(ratingKey: String, maxKbps: Int, sessionId: String) -> URL? {
        inner.transcodeURL(ratingKey: ServerRef.local(ratingKey), maxKbps: maxKbps, sessionId: sessionId)
    }
    func endTranscode(_ ratingKey: String) async { await inner.endTranscode(ServerRef.local(ratingKey)) }
    func posterURL(thumb: String, width: Int) -> URL? {
        inner.posterURL(thumb: ServerRef.thumb(thumb).path, width: width)
    }
    func fixFor(cannotPlayHere: Bool, httpStatus: Int, alreadyTranscoding: Bool) -> ServerFix? {
        inner.fixFor(cannotPlayHere: cannotPlayHere, httpStatus: httpStatus, alreadyTranscoding: alreadyTranscoding)
    }
}

enum ServerAddress {
    /// Whether `url` is on the server at `base`, and not merely on an address that starts alike.
    static func holds(_ url: URL, base: String) -> Bool {
        let root = base.hasSuffix("/") ? base : base + "/"
        return root.count > 1 && url.absoluteString.hasPrefix(root)
    }
}

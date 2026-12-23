import Combine
import Foundation
import SwiftUI
import UIKit

// The app's single owner of the media server and Seerr connections: sign-in, the libraries, what
// is being watched, requests and what has arrived. Everything is off until the person connects
// something: with nothing connected no network call is made. All network runs off the main actor
// (the clients are plain async structs); this class only holds the results.

struct DiscoverRow: Identifiable, Equatable {
    let id: String
    let title: String
    let items: [SeerrTitle]
}

@MainActor
final class MediaServerManager: ObservableObject {
    static let shared = MediaServerManager()

    // MARK: Published state

    @Published private(set) var config: MediaServerConfig
    /// The code to enter at plex.tv/link while a sign-in is waiting.
    @Published private(set) var pin: PlexPin?
    @Published var message: String?
    /// Servers to pick from after signing in with more than one.
    @Published private(set) var serversToPick: [PlexServer] = []
    @Published private(set) var link: PlexLink?
    /// Every server's titles, one entry each. The two lists below are what it shows.
    private(set) var library = MultiServerLibrary()
    /// Moves on whenever what the library holds changes, so a title not found in it is looked for again.
    private(set) var libraryTurn = 0
    /// The tags of the servers with no titles here because they did not answer.
    @Published private(set) var silentServers: [String] = []
    @Published private(set) var plexMovies: [ServerItem] = [] { didSet { movieCopyIndex = nil } }
    @Published private(set) var plexShows: [ServerItem] = [] { didSet { showCopyIndex = nil } }
    /// How many servers' titles are here once there are several, else 0. Another server's copies of
    /// titles already listed change neither list, but do change where they play from.
    @Published private(set) var severalRead = 0
    /// The two lists above indexed once, for badging a long list card by card (PlexCopyIndex).
    private var movieCopyIndex: PlexCopyIndex?
    private var showCopyIndex: PlexCopyIndex?

    func plexCopyIndex(isMovie: Bool) -> PlexCopyIndex {
        if isMovie {
            if let index = movieCopyIndex { return index }
            let index = PlexCopyIndex(items: plexMovies, clean: LibraryTitle.clean)
            movieCopyIndex = index
            return index
        }
        if let index = showCopyIndex { return index }
        let index = PlexCopyIndex(items: plexShows, clean: LibraryTitle.clean)
        showCopyIndex = index
        return index
    }
    @Published private(set) var libraryLoaded = false
    /// Titles on the account's Plex watchlist; empty when this profile is not signed in.
    @Published private(set) var plexWatch: [PlexWatch] = []
    private var plexWatchLoaded = false
    /// Favorites on the other servers signed in to, which stand for their watchlists.
    @Published private(set) var serverWatch: [PlexWatch] = []
    private lazy var serverWatchlist = ServerWatchlist(ServerWatchlist.Host(
        tags: { [weak self] in self?.setUpTags ?? [] },
        session: { [weak self] tag in await self?.session(tag: tag) },
        now: { Date() },
        changed: { [weak self] in self?.serverWatch = $0 }))
    @Published private(set) var libraryLoading = false
    /// Each server's libraries, by `ServerRef` tag.
    @Published private(set) var serverLibraries: [String: [ServerLibrary]] = [:]
    /// The Plex server's.
    var availableLibraries: [ServerLibrary] { serverLibraries[ServerRef.plexTag] ?? [] }
    @Published private(set) var continueEntries: [PlexContinueEntry] = []
    @Published private(set) var recentlyAdded: [ServerItem] = []
    @Published private(set) var isSigningIn = false

    @Published private(set) var seerrSignedIn = false
    @Published private(set) var discoverMovies: [DiscoverRow] = []
    @Published private(set) var discoverShows: [DiscoverRow] = []
    @Published private(set) var discoverLoading = false
    @Published private(set) var openRequests: [OpenRequest] = []
    @Published private(set) var readyBoard = ReadyBoard()
    /// A title that has just arrived, shown as a banner while the app is open.
    @Published var readyBanner: RequestedTitle?

    // MARK: Plumbing

    private let defaults = UserDefaults.standard
    let transport: MediaTransport
    private let seerrReach = SeerrReach()
    private var signInTask: Task<Void, Never>?
    private var dismissedKeys = Set<String>()
    private var hidden: [String: Int64] = [:]
    private var hiddenOrder: [String] = []
    /// What each server last said is next or part way, and has recently added, by tag.
    private var onDeck: [String: [ServerItem]] = [:]
    private var recents: [String: [ServerItem]] = [:]
    /// Moves when a server's sign-in, server or libraries change, so an answer to the old one is dropped.
    private var serverTurns: [String: Int] = [:]
    /// A change arrived while the libraries were being read: read them once more.
    private var readAgain = false
    private lazy var watch = ServerWatch(ServerWatch.Host(
        library: { [weak self] in self?.library ?? MultiServerLibrary() },
        session: { [weak self] tag in await self?.session(tag: tag) },
        serverIds: { [weak self] in self?.reportIds ?? [:] },
        nowMs: { Int64(Date().timeIntervalSince1970 * 1000) },
        save: { [weak self] in self?.savePending($0) },
        amend: { [weak self] owner, change in self?.amendPending(of: owner, change) }))
    /// The token and address of each server with its own users, once read from the Keychain.
    private var secrets: [ServerKind: (token: String, address: String)] = [:]
    /// The ones that have answered at their address and are the server signed in to.
    @Published private(set) var reached: Set<ServerKind> = []
    private var probes: [ServerKind: Task<Bool, Never>] = [:]
    /// What is being played on each, kept across the sessions that report it.
    private var plays: [ServerKind: ServerPlays] = [:]
    /// The server a request server said it uses, when it refused the sign-in tried.
    @Published private var seerrAsked: ServerKind?
    private var requestNames: [String: RequestedTitle] = [:]
    private var requestsCheckedAt: Date?
    /// "movie:123" to when a server last saw it watched, in ms. Presence means the title is on the server.
    private var tmdbOnServer: [String: Int64] = [:]
    private var seerrSession: String?
    /// When each server last did not answer, so every caller does not wait out its own timeout.
    private var away: [ServerKind: AwayMemory] = [:]
    /// The search for Plex's address under way, shared by everyone who needs it meanwhile.
    private var linkTask: Task<PlexLink?, Never>?
    /// Moves on every Plex sign-in started or cancelled, so one that ends clears only its own state.
    private var signInRun = 0
    /// The last New in Your Library row read for movies and for shows, kept a few minutes.
    private var arrivalsRead: [Bool: (key: String, at: Date, rows: [(item: ServerItem, label: String)])] = [:]

    private static let configKey = "mediaServer.config.v1"
    private static let hiddenKey = "mediaServer.hidden.v1"
    private static let pendingKey = "mediaServer.pending.v1"
    private static let boardKey = "mediaServer.board.v1"
    private static let clientKey = "mediaServer.clientId.v1"
    private static let indexKey = "mediaServer.onserver.v1"
    private static let perProfileKey = "mediaServer.perProfile.v1"
    private static let requestNamesKey = "mediaServer.requestNames.v1"
    /// Shared setup parts that could not be applied because a server did not answer. Default profile only.
    private static let unappliedKey = "mediaServer.unapplied.v1"

    /// The key suffix for whoever is using the app now.
    private var scope = ""
    private var profileWatch: AnyCancellable?
    /// Moves on every profile switch, so views that gate on the profile (mayRequest) redraw.
    @Published private(set) var profileSwitches = 0
    @Published private(set) var perProfile = UserDefaults.standard.bool(forKey: "mediaServer.perProfile.v1")

    private func scoped(_ key: String) -> String { key + scope }

    private var activeProfileToken: String {
        guard let pid = DsyncLocal.activeDispatcharrPlaylist()?.id.uuidString,
              let profile = ProfileManager.shared.activeProfile(pid), !profile.isDefault else { return "" }
        return profile.id
    }

    /// Whether the signed-in account is this profile's own, so its watching may be reported to it.
    var reportsForCurrentProfile: Bool { perProfile || activeProfileToken.isEmpty }

    /// `record` false for a choice that came from another device: it is no change made here.
    func setPerProfile(_ on: Bool, record: Bool = true) {
        perProfile = on
        defaults.set(on, forKey: Self.perProfileKey)
        if record {
            MediaSharedStore.record(part: SharedSetup.perProfile, value: SharedSetup.flagEntry(on, changedAt: now()))
        }
        rescope()
    }

    /// The time to stamp a change made here: after the last one, even when that came from a clock ahead.
    private func stampAfter(_ before: Int64) -> Int64 { SharedSetup.stamp(after: before, now: now()) }

    /// Reads the sign-in belonging to whoever is using the app now.
    private func rescope() {
        let next = MediaScope.suffix(perProfile: perProfile, token: activeProfileToken)
        guard next != scope else { return }
        cancelPlexSignIn()
        MediaPlaylistWatch.shared.accountLeaves()
        scope = next
        keptServerToken = nil
        loadStored()
        link = nil
        linkTask = nil
        away = [:]
        arrivalsRead = [:]
        // Another profile's Plex watchlist is not this one's, and must not be adopted into its Watchlist.
        plexWatch = []
        plexWatchLoaded = false
        serversToPick = []
        for tag in Set(serverLibraries.keys).union(setUpTags) { serverTurns[tag, default: 0] += 1 }
        library = MultiServerLibrary()
        libraryTurn += 1
        silentServers = []
        onDeck = [:]
        recents = [:]
        continueEntries = []
        plexMovies = []
        plexShows = []
        recentlyAdded = []
        serverLibraries = [:]
        libraryLoaded = false
        tmdbOnServer = [:]
        discoverMovies = []
        discoverShows = []
        openRequests = []
        Task { await loadLibraryIfNeeded() }
    }

    /// Gives every profile the sign-in in use now.
    func applyToAllProfiles() {
        guard perProfile, let pid = DsyncLocal.activeDispatcharrPlaylist()?.id.uuidString else { return }
        let secrets = [MediaServerSecretKey.plexAccount, MediaServerSecretKey.plexServer, MediaServerSecretKey.seerrSession]
            + ServerKind.userKinds.flatMap { [MediaServerSecretKey.token($0), MediaServerSecretKey.address($0)] }
        // A sign-in that cannot be read this moment (the Keychain is locked) would be deleted from
        // every other profile.
        let unreadable = (config.plexAccountName != nil && !plexSignedIn) || (config.plexServerId != nil && plexServerToken == nil)
            || ServerKind.userKinds.contains { config[$0].connected && signIn($0) == nil }
        guard !unreadable else {
            message = "This sign-in cannot be read right now. Try again in a moment."
            return
        }
        var copy = config
        if plexSignedIn || copy.plexChangedAt > 0 { copy.plexChangedAt = stampAfter(copy.plexChangedAt) }
        for kind in ServerKind.userKinds where copy[kind].connected || copy[kind].changedAt > 0 { copy[kind].changedAt = stampAfter(copy[kind].changedAt) }
        let data = try? JSONEncoder().encode(copy)
        let suffixes = ProfileManager.shared.profiles(pid).map {
            MediaScope.suffix(perProfile: true, token: $0.isDefault ? "" : $0.id)
        }
        for suffix in suffixes where suffix != scope {
            let theirs = defaults.data(forKey: Self.configKey + suffix)
                .flatMap { try? JSONDecoder().decode(MediaServerConfig.self, from: $0) } ?? MediaServerConfig()
            if theirs.plexServerId != copy.plexServerId
                || KeychainHelper.load(key: MediaServerSecretKey.plexAccount + suffix) != plexAccountToken {
                watch.accountEnded(.plex, owner: suffix)
            }
            for kind in ServerKind.userKinds
            where theirs[kind].serverId != copy[kind].serverId || theirs[kind].userId != copy[kind].userId {
                watch.accountEnded(kind, owner: suffix)
            }
            defaults.set(data, forKey: Self.configKey + suffix)
            for key in secrets {
                if let value = KeychainHelper.load(key: scoped(key)) { _ = KeychainHelper.save(value, for: key + suffix) }
                else { _ = KeychainHelper.delete(key + suffix) }
            }
        }
        message = "Every profile now uses this account."
    }

    private func loadStored() {
        config = defaults.data(forKey: scoped(Self.configKey))
            .flatMap { try? JSONDecoder().decode(MediaServerConfig.self, from: $0) } ?? MediaServerConfig()
        let saved = defaults.data(forKey: scoped(Self.hiddenKey)).flatMap { try? JSONDecoder().decode(HiddenState.self, from: $0) }
        hidden = saved?.hidden ?? [:]
        hiddenOrder = saved?.order ?? []
        watch.reset(pending: PendingReports.decode(defaults.string(forKey: scoped(Self.pendingKey))), owner: scope)
        readyBoard = defaults.data(forKey: scoped(Self.boardKey))
            .flatMap { try? JSONDecoder().decode(ReadyBoard.self, from: $0) } ?? ReadyBoard()
        dismissedKeys = Set(readyBoard.dismissed)
        seerrSession = KeychainHelper.load(key: scoped(MediaServerSecretKey.seerrSession))
        seerrSignedIn = seerrSession != nil
        // This profile's requests are read at once, not after the last profile's 20 seconds.
        requestsCheckedAt = nil
        requestNames = defaults.data(forKey: scoped(Self.requestNamesKey))
            .flatMap { try? JSONDecoder().decode([String: RequestedTitle].self, from: $0) } ?? [:]
        ServerKind.userKinds.forEach { forgetConnection($0) }
        seerrAsked = nil
        updateNaming()
    }

    /// The names the app uses for what is set up now.
    private func updateNaming() {
        let requests: ServerKind? = config.seerrConnected ? (config.seerrKind.flatMap { ServerKind(rawValue: $0) } ?? .plex) : nil
        ServerNaming.setUp(Array(connectedKinds), requests: requests)
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    init() {
        transport = URLSessionMediaTransport(userAgent: "AerioTV/\(Self.version)")
        config = MediaServerConfig()
        scope = MediaScope.suffix(perProfile: perProfile, token: activeProfileToken)
        loadStored()
        // The published value is read after it has changed, hence the hop.
        profileWatch = ProfileManager.shared.$activeProfileIds.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.rescope(); self?.profileSwitches += 1 } }
    }

    private struct HiddenState: Codable {
        var hidden: [String: Int64]
        var order: [String]
    }

    // MARK: Derived

    var plexConnected: Bool { config.plexConnected && plexServerToken != nil }
    /// Whether the server of this kind is set up and signed in to.
    func connected(_ kind: ServerKind) -> Bool { kind == .plex ? plexConnected : signIn(kind) != nil }
    var connectedKinds: Set<ServerKind> { Set(ServerKind.allCases.filter { connected($0) }) }
    /// A server other than Plex is, so wording must not name Plex alone.
    var othersConnected: Bool { ServerKind.userKinds.contains { connected($0) } }
    private func tag(_ kind: ServerKind) -> String? {
        kind == .plex ? ServerRef.plexTag : config[kind].serverId.map { kind.tag($0) }
    }
    /// The request server needs the account it was signed in to with.
    var seerrConnected: Bool {
        guard config.seerrConnected else { return false }
        return config.seerrViaPlex ? plexAccountToken != nil : ServerKind.userKinds.contains { config.seerrVia($0) && connected($0) }
    }
    /// The server whose password a request server's sign-in takes here; nil when Plex signs in.
    var seerrPasswordKind: ServerKind? {
        var signedIn = connectedKinds
        if plexSignedIn { signedIn.insert(.plex) }
        let via: ServerKind? = config.seerrConnected ? (config.seerrKind.flatMap { ServerKind(rawValue: $0) } ?? .plex) : nil
        return SeerrConnector.passwordKind(via: via, asked: seerrAsked, signedIn: signedIn)
    }
    /// Connected here or by another device, but its sign-in has to be made again with a password.
    var seerrNeedsPassword: Bool { config.seerrConnected && !config.seerrViaPlex && !seerrSignedIn }
    /// With neither connected the tabs and rows this feature adds stay hidden. The request server
    /// counts only for a profile that may use it: a Kids profile with only a request server gets
    /// no views (Android parity).
    var anyConnected: Bool { serverConnected || mayRequest }
    /// A media server, of any kind, is set up and signed in to.
    var serverConnected: Bool { !setUpTags.isEmpty }
    /// The `ServerRef` tags of the servers set up, in the order they are offered.
    var setUpTags: [String] {
        connectedKinds.sorted { $0.label < $1.label }.compactMap { tag($0) }
    }
    /// The id each server's held reports are filed under. From the setup, not the Keychain: a
    /// sign-in that cannot be read this moment still keeps its held reports.
    private var reportIds: [String: String] {
        var ids: [String: String] = [:]
        if let id = config.plexServerId { ids[ServerRef.plexTag] = id }
        for kind in ServerKind.userKinds where config[kind].connected {
            if let tag = tag(kind) { ids[tag] = tag }
        }
        return ids
    }
    var route: ServerRoute? { link.map { PlexAccess.route($0.connection) } }
    var plexSignedIn: Bool { plexAccountToken != nil }

    /// Moves when "Not Now" is chosen, so the card goes away.
    @Published private var promptDismissals = 0

    private var promptKey: String {
        "mediaServer.promptDismissed.v1" + MediaScope.suffix(perProfile: true, token: activeProfileToken)
    }

    var asksForPlex: Bool {
        // The default profile, which sets the household up, keeps its sign-in under the plain name.
        let household = SharedSetup.plexOf(MediaSharedStore.stored()) != nil
            || KeychainHelper.load(key: MediaServerSecretKey.plexAccount) != nil
        return SharedSetup.asksForPlex(household: household, signedIn: plexSignedIn, isChild: isChildProfile,
                                       dismissed: defaults.bool(forKey: promptKey))
    }

    /// "Not Now", kept for each profile.
    func dismissPlexPrompt() {
        defaults.set(true, forKey: promptKey)
        promptDismissals += 1
    }

    private var plexAccountToken: String? { KeychainHelper.load(key: scoped(MediaServerSecretKey.plexAccount)) }
    /// The Plex server's token, read from the Keychain once: every poster and row asks for it (through
    /// `plexConnected` too). Nil is not kept, so one a locked Keychain could not give is read again.
    private var keptServerToken: String?
    var plexServerToken: String? {
        if let keptServerToken { return keptServerToken }
        keptServerToken = KeychainHelper.load(key: scoped(MediaServerSecretKey.plexServer))
        return keptServerToken
    }

    private func keepServerToken(_ token: String?) {
        keptServerToken = token
        if let token { _ = KeychainHelper.save(token, for: scoped(MediaServerSecretKey.plexServer)) }
        else { _ = KeychainHelper.delete(scoped(MediaServerSecretKey.plexServer)) }
    }

    var clientId: String {
        if let id = defaults.string(forKey: Self.clientKey) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Self.clientKey)
        return id
    }

    // MARK: Watchlists

    /// Reads the watchlists the servers' accounts hold: Plex's, and the others' favorites.
    func refreshWatchlists() async {
        async let favorites: Void = serverWatchlist.refresh()
        await refreshPlexWatchlist()
        await favorites
    }

    /// Puts a title on (or takes it off) the watchlist of every server account signed in here.
    func setWatchlisted(_ on: Bool, title: String, year: Int?, isMovie: Bool, tmdbId: String? = nil) async {
        async let plex: Void = setPlexWatchlisted(on, title: title, year: year, isMovie: isMovie)
        if othersConnected, let copy = plexCopy(isMovie: isMovie, title: VODDisplayItem.strippingTrailingYears(title), year: year, tmdbId: tmdbId) {
            await serverWatchlist.set(copies(of: copy).map(\.ratingKey), on: on)
        }
        await plex
    }

    private func refreshPlexWatchlist() async {
        guard let token = plexAccountToken else { plexWatch = []; plexWatchLoaded = false; return }
        let profile = scope
        let list = await plexClient.watchlist(token: token)
        // Another profile or account took over while plex.tv answered: this list is not its.
        guard let list, scope == profile, plexAccountToken == token else { return }
        plexWatch = list
        plexWatchLoaded = true
    }

    /// Puts a title on (or takes it off) the Plex watchlist. Quiet when not signed in or Plex says no.
    private func setPlexWatchlisted(_ on: Bool, title: String, year: Int?, isMovie: Bool, key: String? = nil) async {
        guard let token = plexAccountToken else { return }
        let profile = scope
        let client = plexClient
        let found: PlexWatch
        if let key {
            found = PlexWatch(discoverKey: key, isMovie: isMovie, title: title, year: year, tmdbId: nil)
        } else if let hit = await client.catalogSearch(token: token, query: title)
                    .flatMap({ PlexWatchMatch.pick($0, title: title, year: year, isMovie: isMovie, tmdbId: nil) }) {
            found = hit
        } else { return }
        guard await client.setWatchlisted(token: token, discoverKey: found.discoverKey, on: on), scope == profile else { return }
        plexWatch = plexWatch.filter { $0.discoverKey != found.discoverKey } + (on ? [found] : [])
    }

    private struct Adopted: Codable, Equatable { var tmdb: String; var vodID: String; var serverID: String }

    private var adoptedKey: String {
        "mediaServer.watchlistAdopted.v1" + MediaScope.suffix(perProfile: true, token: activeProfileToken)
    }

    private func adopted() -> [Adopted] {
        defaults.data(forKey: adoptedKey).flatMap { try? JSONDecoder().decode([Adopted].self, from: $0) } ?? []
    }

    /// Brings the servers' watchlists into the app's own Watchlist. A title is matched by TMDB id only, so a
    /// look-alike name never lands there; one the playlist and the server both have is listed once.
    /// A title that came from one and has since left them all is dropped again.
    func adoptPlexWatchlist(kind: VODItemType, lookup: ([String]) async -> [String: VODDisplayItem]) async {
        let isMovie = kind != .series
        let profile = scope
        let onServers = plexWatch + serverWatch
        let wanted = Array(Set(onServers.filter { $0.isMovie == isMovie }.compactMap(\.tmdbId)))
        var mine = adopted()
        let hits = wanted.isEmpty ? [:] : await lookup(wanted)
        // Another profile took over meanwhile: these titles are the last one's.
        guard scope == profile else { return }
        for (tmdb, item) in hits where !WatchlistManager.contains(item) && !WatchlistManager.isRemoved(item) {
            WatchlistManager.adopt(item)
            mine.append(Adopted(tmdb: tmdb, vodID: item.id, serverID: item.serverID.uuidString))
        }
        let held = Set(onServers.compactMap(\.tmdbId))
        // Only once every account has answered: a list not fetched yet must not look like an emptied one.
        let known = othersConnected ? serverWatchlist.known && (plexWatchLoaded || !plexSignedIn) : plexWatchLoaded
        if known {
            for a in mine where !held.contains(a.tmdb) {
                WatchlistManager.remove(vodID: a.vodID, serverID: a.serverID, alsoPlex: false)
            }
        }
        if known { mine.removeAll { !held.contains($0.tmdb) } }
        if let data = try? JSONEncoder().encode(mine) { defaults.set(data, forKey: adoptedKey) }
    }

    var plexClient: PlexClient { PlexClient(transport: transport, clientId: clientId) }

    private func save() {
        if let data = try? JSONEncoder().encode(config) { defaults.set(data, forKey: scoped(Self.configKey)) }
    }
    private func saveHidden() {
        if let data = try? JSONEncoder().encode(HiddenState(hidden: hidden, order: hiddenOrder)) { defaults.set(data, forKey: scoped(Self.hiddenKey)) }
    }
    private func savePending(_ list: [PendingReports.Report]) { defaults.set(PendingReports.encode(list), forKey: scoped(Self.pendingKey)) }
    /// Changes the reports held for a profile that is not the one in use now.
    private func amendPending(of owner: String, _ change: ([PendingReports.Report]) -> [PendingReports.Report]) {
        let held = PendingReports.decode(defaults.string(forKey: Self.pendingKey + owner))
        let left = change(held)
        if left != held { defaults.set(PendingReports.encode(left), forKey: Self.pendingKey + owner) }
    }
    /// The sign-in to this kind of server is about to end or be replaced: what was not sent for it is
    /// let go, never sent for whoever signs in next. Called before anything of it is changed.
    private func accountEnds(_ kind: ServerKind) {
        MediaPlaylistWatch.shared.accountLeaves(kind)
        watch.accountEnded(kind)
    }

    /// The board as it stands. A title dismissed once and asked for again is no longer dismissed
    /// (RequestRules.update), so its arrival is announced; dismissing writes the board itself.
    private func saveBoard() {
        if let data = try? JSONEncoder().encode(readyBoard) { defaults.set(data, forKey: scoped(Self.boardKey)) }
    }

    func update(_ change: (inout MediaServerConfig) -> Void) {
        var copy = config
        change(&copy)
        config = copy
        save()
        updateNaming()
    }

    private func now() -> Int64 { Int64(Date().timeIntervalSince1970) }
    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: Plex sign-in

    func beginPlexSignIn() {
        guard signInTask == nil else { return }
        message = nil
        isSigningIn = true
        signInRun += 1
        let run = signInRun
        signInTask = Task { [weak self] in await self?.runSignIn(run) }
    }

    func cancelPlexSignIn() {
        signInRun += 1
        signInTask?.cancel()
        signInTask = nil
        pin = nil
        isSigningIn = false
    }

    private func runSignIn(_ run: Int) async {
        // Cancelled and started again: the new sign-in's state is not this one's to clear.
        defer { if signInRun == run { signInTask = nil; pin = nil; isSigningIn = false } }
        guard let code = await plexClient.createPin() else {
            message = "Could not reach Plex. Check your connection and try again."
            return
        }
        pin = code
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            if let token = await plexClient.checkPin(code) {
                if !Task.isCancelled { await finishSignIn(token: token) }
                return
            }
        }
        if !Task.isCancelled { message = "The code expired. Try again." }
    }

    private func finishSignIn(token: String) async {
        let profile = scope
        let account = await plexClient.account(token: token)
        // Left, or another profile took over, while plex.tv answered.
        guard !Task.isCancelled, scope == profile else { return }
        // Another account over the one here: that one's server, and its token, are not this person's.
        if let before = plexAccountToken, before != token {
            signOutPlexQuietly(at: config.plexChangedAt)
        } else if plexAccountToken == nil {
            accountEnds(.plex)
        }
        _ = KeychainHelper.save(token, for: scoped(MediaServerSecretKey.plexAccount))
        plexWatch = []
        plexWatchLoaded = false
        let stamp = stampAfter(config.plexChangedAt)
        update {
            $0.plexChangedAt = stamp
            $0.plexAccountName = account?.name ?? "Plex"
            $0.plexAccountHasPass = account?.subscriptionActive ?? false
        }
        let servers = await plexClient.servers(token: token)
        guard !Task.isCancelled, scope == profile else { return }
        guard let servers else {
            message = "Signed in, but Plex's server list could not be read. Try again."
            return
        }
        if servers.isEmpty {
            message = "No Plex servers were found for this account."
        } else if servers.count == 1 {
            await chooseServer(servers[0])
        } else {
            serversToPick = servers
        }
        await applyWaitingSetup(.plex)
    }

    /// `stamp`: when the choice was made; nil for one made here now. One that came from another
    /// device keeps that device's time, so it does not look like a newer change made here.
    /// `shared`: it came from another device, so it is not recorded and says nothing in settings.
    func chooseServer(_ server: PlexServer, stamp: Int64? = nil, shared: Bool = false) async {
        let profile = scope
        serversToPick = []
        // Another server's titles have other keys, or the same key for another title.
        if config.plexServerId != server.id { accountEnds(.plex) }
        keepServerToken(server.accessToken)
        let at = stamp ?? stampAfter(config.plexChangedAt)
        update {
            $0.plexServerId = server.id
            $0.plexServerName = server.name
            $0.plexConnections = server.connections
            $0.plexLibraries = nil
            $0.plexChangedAt = at
        }
        resetLink()
        forgetTitles(of: ServerRef.plexTag)
        let found = await ensureLink()
        // Another profile took over while the server answered.
        guard scope == profile else { return }
        guard found != nil else {
            if !shared { message = "Could not reach \(server.name). Check that it is on and try again." }
            return
        }
        if !shared { recordPlex() }
        await reloadLibrary(changed: true)
    }

    func signOutPlex() {
        cancelPlexSignIn()
        accountEnds(.plex)
        // A request server signed in to with another server stays.
        let keepsSeerr = config.seerrURL != nil && !config.seerrViaPlex
        if !keepsSeerr { disconnectSeerr(record: false) }
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.plexAccount))
        keepServerToken(nil)
        let stamp = stampAfter(config.plexChangedAt)
        update {
            $0.clearPlex()
            $0.plexChangedAt = stamp
        }
        resetLink()
        plexWatch = []
        plexWatchLoaded = false
        serversToPick = []
        forgetTitles(of: ServerRef.plexTag)
        recordRemoved(keepsSeerr ? [SharedSetup.plex] : [SharedSetup.plex, SharedSetup.seerr])
    }

    /// Switch servers: the account stays signed in.
    func changeServer() async {
        guard let token = plexAccountToken else { return }
        let profile = scope
        let servers = await plexClient.servers(token: token)
        // Another profile or account took over while plex.tv answered: these are not its servers.
        guard scope == profile, plexAccountToken == token else { return }
        guard let servers else {
            message = "Plex's server list could not be read. Try again."
            return
        }
        serversToPick = servers
    }

    // MARK: Servers with their own users (Emby, Jellyfin)

    private var embyClient: EmbyClient { EmbyClient(transport: transport, deviceId: clientId, version: Self.version) }
    private var jellyfinClient: JellyfinClient { JellyfinClient(transport: transport, deviceId: clientId, version: Self.version) }

    /// The steps of a sign-in, for a screen that offers one.
    func signInModel(_ kind: ServerKind) -> ServerSignInModel {
        let keep: @MainActor (UserServer, UserSignIn) -> Void = { [unowned self] server, signIn in self.signedIn(kind, server, signIn) }
        let pause: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(ServerSignInModel.pollSeconds)) }
        if kind == .jellyfin {
            return JellyfinSignInModel(JellyfinSignInModel.Host(client: { [unowned self] in self.jellyfinClient }, signedIn: keep, pause: pause))
        }
        return EmbySignInModel(EmbySignInModel.Host(
            client: { [unowned self] in self.embyClient },
            connect: { [unowned self] in EmbyConnect(transport: self.transport, deviceId: self.clientId, version: Self.version) },
            signedIn: keep, pause: pause))
    }

    /// The token and address, kept in the Keychain. Read again until found: the Keychain can be
    /// locked when the app starts in the background.
    private func signIn(_ kind: ServerKind) -> (token: String, address: String)? {
        guard config[kind].connected else { return nil }
        if let kept = secrets[kind] { return kept }
        guard let token = KeychainHelper.load(key: scoped(MediaServerSecretKey.token(kind))),
              let address = KeychainHelper.load(key: scoped(MediaServerSecretKey.address(kind))) else { return nil }
        secrets[kind] = (token, address)
        return (token, address)
    }

    func route(_ kind: ServerKind) -> ServerRoute? { signIn(kind).map { ServerPlayback.route($0.address) } }
    /// Where the servers signed in to are, for finding a request server beside one.
    var userServerAddresses: [String] { ServerKind.userKinds.compactMap { signIn($0)?.address } }

    private func signedIn(_ kind: ServerKind, _ server: UserServer, _ signIn: UserSignIn) {
        message = nil
        adopt(kind, server, signIn, libraries: nil, stamp: stampAfter(config[kind].changedAt))
        recordServer(kind)
        Task {
            // What other devices shared that waited for this sign-in.
            await applyWaitingSetup(kind)
            await reloadLibrary(changed: true)
        }
    }

    /// Keeps a sign-in. Makes no request: the server is asked when a screen next needs it.
    private func adopt(_ kind: ServerKind, _ server: UserServer, _ signIn: UserSignIn, libraries: [String]?, stamp: Int64) {
        let before = self.tag(kind)
        if config[kind].serverId != signIn.serverId || config[kind].userId != signIn.userId { accountEnds(kind) }
        _ = KeychainHelper.save(signIn.token, for: scoped(MediaServerSecretKey.token(kind)))
        _ = KeychainHelper.save(server.address, for: scoped(MediaServerSecretKey.address(kind)))
        forgetConnection(kind)
        secrets[kind] = (signIn.token, server.address)
        update {
            $0[kind] = ServerAccount(serverId: signIn.serverId, serverName: server.name, userId: signIn.userId,
                                     userName: signIn.userName, libraries: libraries, changedAt: stamp)
        }
        for tag in Set([before, self.tag(kind)].compactMap { $0 }) { forgetTitles(of: tag) }
        libraryReadAt = .distantPast
    }

    private func forgetConnection(_ kind: ServerKind) {
        secrets[kind] = nil
        reached.remove(kind)
        probes[kind] = nil
        away[kind] = nil
        plays[kind] = ServerPlays()
        serverWatchlist.reset()
    }

    func signOut(_ kind: ServerKind) { signOut(kind, stamp: stampAfter(config[kind].changedAt), record: true) }

    private func signOut(_ kind: ServerKind, stamp: Int64, record: Bool) {
        // The request server signed in to with this account goes too. The server itself is not told:
        // Jellyfin would end the copies of the sign-in on other devices and profiles.
        accountEnds(kind)
        let takesSeerr = config.seerrVia(kind)
        if takesSeerr { disconnectSeerr(record: false) }
        let tag = self.tag(kind)
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.token(kind)))
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.address(kind)))
        forgetConnection(kind)
        update { $0[kind] = ServerAccount(changedAt: stamp) }
        if let tag { forgetTitles(of: tag) }
        if record { recordRemoved(takesSeerr ? [SharedSetup.part(kind), SharedSetup.seerr] : [SharedSetup.part(kind)]) }
    }

    func setLibraries(_ keys: [String]?, of kind: ServerKind) {
        let stamp = stampAfter(config[kind].changedAt)
        update { $0[kind].libraries = keys; $0[kind].changedAt = stamp }
        recordServer(kind)
        Task { await reloadLibrary(changed: true) }
    }

    func libraryChoices(_ kind: ServerKind) -> [ServerLibrary] { tag(kind).flatMap { serverLibraries[$0] } ?? [] }

    /// Asks the server again whether it is there, for when the network changed.
    func reconnect(_ kind: ServerKind) async {
        reached.remove(kind)
        // Asked at once, not after the while an unanswered server is left alone.
        away[kind] = nil
        arrivalsRead = [:]
        message = nil
        await reloadLibrary(changed: true)
        if connected(kind), !reached.contains(kind) { message = ServerSignInCopy.unreachable(config[kind].serverName ?? kind.label) }
    }

    /// Whether the server is at its address, asked once: something else may answer there by now,
    /// and it must not be sent the token.
    private func reach(_ kind: ServerKind) async -> Bool {
        if reached.contains(kind) { return true }
        guard let address = signIn(kind)?.address, let id = config[kind].serverId else { return false }
        // It did not answer moments ago: every poster and report would wait out its own timeout.
        let server = "\(id)|\(address)"
        if away[kind]?.isAway(server, now: Date()) == true { return false }
        let client: any UserServerClient = kind == .jellyfin ? jellyfinClient : embyClient
        let probe = probes[kind] ?? Task { await client.serverInfo(address)?.id.lowercased() == id.lowercased() }
        probes[kind] = probe
        let there = await probe.value
        // Someone else waiting for the same answer took it first.
        if reached.contains(kind) { return true }
        // Another sign-in or profile took over while it answered.
        guard probes[kind] == probe else { return false }
        probes[kind] = nil
        if there {
            reached.insert(kind)
            away[kind] = nil
        } else {
            away[kind, default: AwayMemory()].away(server, now: Date())
        }
        return there
    }

    private func userSession(_ kind: ServerKind, tag: String) -> (any MediaServerSession)? {
        guard reached.contains(kind), let signIn = self.signIn(kind), let user = config[kind].userId else { return nil }
        let route = ServerPlayback.route(signIn.address), playing = plays[kind] ?? ServerPlays()
        plays[kind] = playing
        if kind == .jellyfin {
            return JellyfinMediaSession(client: jellyfinClient, baseURL: JellyfinClient.base(signIn.address), token: signIn.token,
                                        userId: user, serverId: tag, libraryKeys: config[kind].libraries, route: route, plays: playing)
        }
        return EmbyMediaSession(client: embyClient, baseURL: EmbyClient.base(signIn.address), token: signIn.token,
                                userId: user, serverId: tag, libraryKeys: config[kind].libraries, route: route, plays: playing)
    }

    /// Drops what is shown from one server: it was signed out of, or another one took its place.
    private func forgetTitles(of tag: String) {
        serverTurns[tag, default: 0] += 1
        library.keepOnly(Set(library.servers.map(\.tag)).subtracting([tag]))
        libraryTurn += 1
        if silentServers.contains(tag) { silentServers.removeAll { $0 == tag } }
        onDeck[tag] = nil
        recents[tag] = nil
        serverLibraries[tag] = nil
        publishLibrary()
        publishRecents()
        rebuildContinue()
        libraryLoaded = !library.servers.isEmpty
        if libraryLoaded {
            indexForRequests()
        } else {
            tmdbOnServer = [:]
            defaults.removeObject(forKey: scoped(Self.indexKey))
        }
    }

    /// Shows what the library holds now. A list that did not change is left alone, so reading the
    /// same titles again after a launch or a minute redraws nothing.
    private func publishLibrary() {
        if plexMovies != library.movies { plexMovies = library.movies }
        if plexShows != library.shows { plexShows = library.shows }
        let several = library.servers.count > 1 ? library.servers.count : 0
        if severalRead != several { severalRead = several }
    }

    private func publishRecents() {
        let all = MultiServerLibrary.recents(recents)
        if recentlyAdded != all { recentlyAdded = all }
    }

    private func currentServer() -> PlexServer? {
        guard let id = config.plexServerId, let token = plexServerToken, !config.plexConnections.isEmpty else { return nil }
        return PlexServer(id: id, name: config.plexServerName ?? "Server", owned: true, accessToken: token, connections: config.plexConnections)
    }

    /// Forgets the address Plex was reached at, so the next call finds the best one again, at once.
    func resetLink() {
        link = nil
        linkTask = nil
        away[.plex] = nil
        arrivalsRead = [:]
    }

    /// The address Plex is being reached at, found when first needed and kept. Everyone who needs it
    /// meanwhile waits for the same search; after one finds none, the next asks only after a while.
    func ensureLink() async -> PlexLink? {
        if let link { return link }
        guard let server = currentServer() else { return nil }
        let profile = scope
        let who = "\(server.id)|\(profile)"
        if away[.plex]?.isAway(who, now: Date()) == true { return nil }
        let search = linkTask ?? Task { await self.findLink(server, profile: profile) }
        linkTask = search
        let found = await search.value
        if linkTask == search { linkTask = nil }
        // Another profile or server took over while Plex answered: this address is not its.
        guard scope == profile, config.plexServerId == server.id else { return nil }
        if let found {
            link = found
            away[.plex] = nil
        } else {
            away[.plex, default: AwayMemory()].away(who, now: Date())
        }
        return found
    }

    /// The stored addresses first. When none answers, plex.tv is asked where the server is now: its
    /// addresses change with the network and the server's settings.
    private func findLink(_ server: PlexServer, profile: String) async -> PlexLink? {
        let client = plexClient
        if let found = await client.connect(server) { return found }
        guard let token = plexAccountToken, let servers = await client.servers(token: token),
              let fresh = servers.first(where: { $0.id == server.id }), fresh.connections != server.connections,
              let found = await client.connect(fresh) else { return nil }
        guard scope == profile, config.plexServerId == server.id, plexAccountToken == token else { return nil }
        // Kept without a stamp: the same server at new addresses is no change of setup.
        keepServerToken(fresh.accessToken)
        update { $0.plexConnections = fresh.connections }
        return found
    }

    // MARK: The servers' libraries

    func setLibraries(_ keys: [String]?) {
        let stamp = stampAfter(config.plexChangedAt)
        update { $0.plexLibraries = keys; $0.plexChangedAt = stamp }
        recordPlex()
        Task { await reloadLibrary(changed: true) }
    }

    func loadLibraryIfNeeded() async {
        guard serverConnected, !libraryLoaded, !libraryLoading else { return }
        await reloadLibrary()
    }

    private var libraryReadAt = Date.distantPast
    private var silentAskedAt = Date.distantPast

    /// Read the libraries again when the last answer is a minute old.
    func reloadLibraryIfStale() async {
        guard Date().timeIntervalSince(libraryReadAt) >= 60, mayWorkInBackground else {
            await askSilentServers()
            return
        }
        await reloadLibrary()
    }

    /// Asks the servers that did not answer once more, sooner than the rest are read again.
    func askSilentServers() async {
        guard !silentServers.isEmpty, mayWorkInBackground,
              Date().timeIntervalSince(silentAskedAt) >= AwayMemory.retrySeconds else { return }
        let silent = Set(silentServers)
        await ServerLibraryReader.toTheEnd { await self.readLibrary(changed: false, only: silent) }
    }

    /// A person pressed Retry in the library: the servers that did not answer are asked again at once.
    func retrySilentServers() async {
        for tag in silentServers { retryServer(of: ServerRef.global(tag: tag, "")) }
        await reloadLibrary(changed: true)
    }

    /// `asked` were just asked. One signed in to meanwhile has not had its turn yet.
    private func noteSilentServers(asked: [String]) {
        let silent = setUpTags.filter { tag in
            !library.servers.contains { $0.tag == tag } && (asked.contains(tag) || silentServers.contains(tag))
        }
        if silentServers != silent { silentServers = silent }
    }

    /// Reads every server's libraries, all at once. A server that does not answer keeps the titles
    /// it had and holds up none of the others. `changed` says what is to be read is not what a read
    /// already under way asked for, so another follows it.
    ///
    /// The page that asked may go away meanwhile; the read still finishes.
    func reloadLibrary(changed: Bool = false) async {
        // What a server newly holds is read again too.
        if changed { arrivalsRead = [:] }
        await ServerLibraryReader.toTheEnd { await self.readLibrary(changed: changed) }
    }

    /// `only` asks just those servers, and leaves the time of the last whole read alone.
    private func readLibrary(changed: Bool, only: Set<String>? = nil) async {
        guard serverConnected else { return }
        guard !libraryLoading else { readAgain = readAgain || changed; return }
        let profile = scope
        let asked = setUpTags.filter { only?.contains($0) ?? true }
        if only == nil { libraryReadAt = Date() }
        silentAskedAt = Date()
        libraryLoading = true
        defer {
            libraryLoading = false
            if readAgain {
                readAgain = false
                Task { await self.reloadLibrary() }
            }
        }
        let turns = serverTurns
        let current: (String) -> Bool = { [weak self] tag in
            guard let self else { return false }
            return self.scope == profile && self.serverTurns[tag] == turns[tag]
        }
        var answered = false
        await ServerLibraryReader.each(asked, session: { [weak self] in await self?.session(tag: $0) }) { server in
            await ServerLibraryReader.read(server) { [weak self] libraries in
                await self?.noteLibraries(libraries, of: server.tag, profile: profile)
            }
        } take: { tag, rows in
            // The profile or the server changed while it answered: this list is the other one's.
            guard current(tag), !rows.saysNothing else { return }
            answered = true
            if self.library.take(rows) {
                self.libraryTurn += 1
                self.publishLibrary()
            }
        }
        // One without this server must never show it. Read again for the profile in use now.
        guard scope == profile else {
            Task { await self.loadLibraryIfNeeded() }
            return
        }
        noteSilentServers(asked: asked.filter(current))
        guard answered else { return }
        libraryLoaded = true
        indexForRequests()
        await refreshContinue()
        await refreshRecentlyAdded()
        await sendPending()
    }

    private func noteLibraries(_ libraries: [ServerLibrary], of tag: String, profile: String) {
        guard scope == profile, setUpTags.contains(tag), serverLibraries[tag] != libraries else { return }
        serverLibraries[tag] = libraries
    }

    func refreshContinue() async {
        let profile = scope
        let turns = serverTurns
        await ServerLibraryReader.each(setUpTags, session: { [weak self] in await self?.session(tag: $0) }) { server in
            await server.onDeck()
        } take: { tag, items in
            guard self.scope == profile, self.serverTurns[tag] == turns[tag] else { return }
            self.onDeck[tag] = items
            self.rebuildContinue()
        }
    }

    private func rebuildContinue() {
        let row = ServerContinue.entries(library, onDeck: onDeck) {
            ContinueHide.visible(lastViewedAt: $0.item.lastViewedAt, hiddenAt: hidden[$0.id])
        }
        if continueEntries != row { continueEntries = row }
    }

    func refreshRecentlyAdded() async {
        let profile = scope
        let turns = serverTurns
        let known = serverLibraries
        await ServerLibraryReader.each(setUpTags, session: { [weak self] in await self?.session(tag: $0) }) { server in
            await ServerLibraryReader.recent(server, libraries: known[server.tag] ?? [])
        } take: { tag, items in
            guard self.scope == profile, self.serverTurns[tag] == turns[tag] else { return }
            self.recents[tag] = items
            self.publishRecents()
        }
    }

    /// Takes a title out of Continue Watching on this device. Nothing is sent to a server.
    func hideFromContinue(_ entry: PlexContinueEntry) {
        hide(entry.isShow ? entry.item.showKey ?? entry.item.ratingKey : entry.item.ratingKey, isMovie: !entry.isShow, lastViewedAt: entry.item.lastViewedAt)
    }

    func hideFromContinue(movie ratingKey: String, lastViewedAt: Int64) {
        hide(ratingKey, isMovie: true, lastViewedAt: lastViewedAt)
    }

    func hideFromContinue(show ratingKey: String, lastViewedAt: Int64) {
        hide(ratingKey, isMovie: false, lastViewedAt: lastViewedAt)
    }

    private func hide(_ ratingKey: String, isMovie: Bool, lastViewedAt: Int64) {
        // Other servers' copies go too, or the title would come back from one of them.
        for copy in library.continueCopies(of: ratingKey, isMovie: isMovie, lastViewedAt: lastViewedAt, onDeck: onDeck) {
            let result = ContinueHide.hide(hidden, order: hiddenOrder, key: copy.id, lastViewedAt: copy.lastViewedAt)
            hidden = result.hidden
            hiddenOrder = result.order
            continueEntries.removeAll { $0.id == copy.id }
        }
        saveHidden()
    }

    func isInContinue(movie ratingKey: String) -> Bool { isInContinue(ratingKey, isMovie: true) }
    func isInContinue(show ratingKey: String) -> Bool { isInContinue(ratingKey, isMovie: false) }

    private func isInContinue(_ ratingKey: String, isMovie: Bool) -> Bool {
        let ids = Set(library.continueCopies(of: ratingKey, isMovie: isMovie, lastViewedAt: 0, onDeck: [:]).map(\.id))
        return continueEntries.contains { ids.contains($0.id) }
    }

    // MARK: Playback and watch state

    /// The server a title is on, by its `ServerRef` key, or nil when it is not set up or has not
    /// been reached yet.
    func currentSession(for key: String) -> TaggedSession? { currentSession(tag: ServerRef.tag(of: key)) }

    /// The kind of the server signed in to under this tag; nil for Plex's, or one no longer set up.
    private func userKind(_ tag: String) -> ServerKind? { ServerKind.userKinds.first { self.tag($0) == tag } }

    func currentSession(tag: String) -> TaggedSession? {
        if let kind = userKind(tag) { return userSession(kind, tag: tag).map { TaggedSession($0) } }
        guard tag == ServerRef.plexTag, let link, let token = plexServerToken, let serverId = config.plexServerId else { return nil }
        return TaggedSession(PlexMediaSession(client: plexClient, link: link, token: token, serverId: serverId,
                                              libraryKeys: config.plexLibraries))
    }

    /// The same, reaching the server first when needed.
    func session(for key: String) async -> TaggedSession? { await session(tag: ServerRef.tag(of: key)) }

    func session(tag: String) async -> TaggedSession? {
        let profile = scope
        if let kind = userKind(tag) {
            // Another profile may be in use by the time it answers, with its own account.
            guard await reach(kind), scope == profile else { return nil }
            return currentSession(tag: tag)
        }
        guard tag == ServerRef.plexTag, await ensureLink() != nil, scope == profile else { return nil }
        return currentSession(tag: tag)
    }

    /// The server stops converting the title, when it was: another stream takes its place, or none does.
    func endTranscode(_ ratingKey: String) async { await currentSession(for: ratingKey)?.endTranscode(ratingKey) }

    /// The address and headers to play one title, or nil when its server cannot be reached.
    func playbackSource(for item: ServerItem, transcode: Bool, sessionId: String, maxKbps: Int = 20_000) async -> (url: URL, headers: [String: String])? {
        guard let server = await session(for: item.ratingKey) else { return nil }
        let url = transcode
            ? server.transcodeURL(ratingKey: item.ratingKey, maxKbps: maxKbps, sessionId: sessionId)
            : item.partKey.flatMap { server.playbackURL(partKey: $0) }
        return url.map { ($0, server.playbackHeaders) }
    }

    /// The full record of a movie or episode (with its file), as the library list may lack it.
    func fullItem(_ ratingKey: String) async -> ServerItem? { await session(for: ratingKey)?.item(ratingKey) }

    /// Nil when the show's server did not answer, which is not a show with no episodes.
    func episodes(of show: ServerItem) async -> [ServerItem]? {
        await session(for: show.ratingKey)?.episodes(showKey: show.ratingKey)
    }

    /// A person pressed Retry on a title: its server is asked again at once, its address found anew.
    func retryServer(of key: String) {
        let tag = ServerRef.tag(of: key)
        arrivalsRead = [:]
        if let kind = userKind(tag) {
            reached.remove(kind)
            away[kind] = nil
        } else if tag == ServerRef.plexTag {
            resetLink()
        }
    }

    /// Tells every server that has the title where this account is. The report takes its place in
    /// line at once, so call it as things happen. One that fails is kept and sent later (newest per title).
    /// `account`: the one a playback started with (`watchAccount`), so nothing goes to the next one's.
    func report(_ title: WatchedTitle, state: String, positionMs: Int64, durationMs: Int64, as account: ServerWatch.Account? = nil) {
        // One a player started with may be another profile's by now, whose servers are not set up here.
        guard account != nil || setUpTags.contains(ServerRef.tag(of: title.key)) else { return }
        let sent = watch.report(title, state: state, positionMs: positionMs, durationMs: durationMs, as: account)
        guard state == "stopped" else { return }
        Task { await sent.value; await self.refreshContinue() }
    }

    /// The account in use now, for a player to report as until it closes.
    var watchAccount: ServerWatch.Account { watch.accountNow() }

    func markWatched(_ title: WatchedTitle, watched: Bool) async {
        guard setUpTags.contains(ServerRef.tag(of: title.key)) else { return }
        await watch.mark(title, watched: watched).value
        await refreshContinue()
    }

    /// Several episodes of a show opened from a server, on every server that has them.
    func markWatched(_ titles: [WatchedTitle], watched: Bool) async {
        let known = titles.filter { setUpTags.contains(ServerRef.tag(of: $0.key)) }
        guard !known.isEmpty else { return }
        await watch.markAll(known, watched: watched).value
        await refreshContinue()
    }

    /// A whole season of a playlist show: each server's copies that are not so already, every
    /// server at once. One server's failure stops none of the others.
    func markSeason(_ copies: [SeasonCopy], watched: Bool) async {
        let tags = setUpTags
        let mine = copies.filter { tags.contains(ServerRef.tag(of: $0.key)) }
        guard !mine.isEmpty else { return }
        await watch.markSeason(mine, watched: watched).value
        await refreshContinue()
    }

    /// Sends what could not be sent before, unless the server has seen the title since.
    private func sendPending() async {
        await watch.sendPending { key in self.plexLibraryItem(ratingKey: key)?.lastViewedAt ?? 0 }
    }

    /// What this account has watched of each server title, for a playlist copy to resume from.
    func plexLibraryItem(ratingKey: String) -> ServerItem? {
        library.find(ratingKey, isMovie: true) ?? continueEntries.first { $0.item.ratingKey == ratingKey }?.item
    }

    /// The title in the media server library with this TMDB id, if any.
    func plexItem(tmdbId: Int, isMovie: Bool) -> ServerItem? {
        let id = String(tmdbId)
        return (isMovie ? plexMovies : plexShows).first { $0.tmdbId == id }
    }

    /// Each server's own list of movies or shows.
    func titleLists(isMovie: Bool) -> [[ServerItem]] { library.servers.map { isMovie ? $0.movies : $0.shows } }

    /// The episodes of a show as each server that has it lists them, asked for at once.
    func episodeLists(show key: String) async -> [[ServerItem]] {
        let shows = library.copies(of: key, isMovie: false).map(\.ratingKey)
        let byTag = Dictionary(shows.map { (ServerRef.tag(of: $0), $0) }) { first, _ in first }
        var lists: [String: [ServerItem]] = [:]
        await ServerLibraryReader.each(shows.map(ServerRef.tag), session: { [weak self] in await self?.session(tag: $0) }) { server in
            guard let show = byTag[server.tag] else { return nil }
            return await server.episodes(showKey: show)
        } take: { tag, items in
            lists[tag] = items
        }
        return shows.compactMap { lists[ServerRef.tag(of: $0)] }
    }

    /// Every server's copy of a title, in the order they are offered. Just the title with one server.
    func copies(of item: ServerItem) -> [ServerItem] {
        let all = library.copies(of: item.ratingKey, isMovie: item.type == .movie)
        return all.isEmpty ? [item] : all
    }

    private func indexForRequests() {
        // A server that has not answered yet still has what it had when last read.
        let whole = Set(library.servers.map(\.tag)).isSuperset(of: setUpTags)
        let map = library.watchIndex(over: whole ? [:] : storedIndex())
        guard tmdbOnServer != map else { return }
        tmdbOnServer = map
        persistIndex()
    }

    private func storedIndex() -> [String: Int64] {
        defaults.data(forKey: scoped(Self.indexKey)).flatMap { try? JSONDecoder().decode([String: Int64].self, from: $0) } ?? [:]
    }

    /// What the servers had when last read, kept so a check made while the app is closed still
    /// knows what arrived since. Written only when it changed.
    private func persistIndex() {
        guard storedIndex() != tmdbOnServer, let data = try? JSONEncoder().encode(tmdbOnServer) else { return }
        defaults.set(data, forKey: scoped(Self.indexKey))
    }

    /// A check made while the app is closed: the newest additions are read and added to what was
    /// known, then the requests are looked at again. Never the whole library.
    func checkRequestsInBackground() async {
        // Audio or picture in picture can be playing while the app is in the background.
        guard seerrConnected, mayWorkInBackground else { return }
        if serverConnected {
            if tmdbOnServer.isEmpty { tmdbOnServer = storedIndex() }
            let profile = scope
            await ServerLibraryReader.each(setUpTags.filter { serverLibraries[$0] == nil },
                                           session: { [weak self] in await self?.session(tag: $0) }) { server in
                await server.libraries()
            } take: { tag, libraries in
                self.noteLibraries(libraries, of: tag, profile: profile)
            }
            await refreshRecentlyAdded()
            for item in recentlyAdded {
                guard let id = item.tmdbId, let t = Int(id) else { continue }
                let key = requestKey(tmdbId: t, isMovie: item.type == .movie)
                if tmdbOnServer[key] == nil { tmdbOnServer[key] = 0 }
            }
            persistIndex()
        }
        await refreshRequests(force: true)
    }

    // MARK: Seerr

    private var seerrConnector: SeerrConnector {
        var names: [ServerKind: String] = [:]
        for kind in ServerKind.userKinds where connected(kind) { names[kind] = config[kind].userName ?? "" }
        return SeerrConnector(transport: transport, plexToken: plexAccountToken, userNames: names)
    }

    /// Connects the request server, signing in with the account of the `kind` of server signed in
    /// to here. A `password`, which every kind but Plex takes, is sent once and never kept. False
    /// only when the request server did not answer, so a setup from another device is tried again.
    /// `shared`: a setup from another device, taken in the background: not recorded, and it never
    /// puts a message on the settings page the person may be using.
    @discardableResult
    func connectSeerr(address: String, home: String, with kind: ServerKind = .plex, password: String = "",
                      shared: Bool = false) async -> Bool {
        func say(_ text: String?) { if !shared { message = text } }
        say(nil)
        let profile = scope
        var homeURL: String?
        let typedHome = home.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typedHome.isEmpty {
            switch SeerrAddress.parse(typedHome) {
            case .ok(let u): homeURL = u
            default: say("The home network address is not valid."); return true
            }
        }
        let baseURL: String
        switch SeerrAddress.parse(address) {
        case .ok(let u): baseURL = u
        case .needsHTTPS: say("That address is on the internet, so it must start with https://."); return true
        case .invalid: say("That is not a valid address."); return true
        }
        // The home address answers first when it can; the main one is the fallback.
        let result = await seerrConnector.connect(kind, password: password, urls: [homeURL, baseURL].compactMap { $0 })
        // Another profile took over while the request server answered.
        guard scope == profile else { return true }
        switch result {
        case .failed(let why, let needs):
            say(why)
            if let needs { seerrAsked = needs }
            return !result.unanswered
        case .connected(let session, let kind):
            if baseURL != config.seerrURL { forgetRequestServerAnswers() }
            keepSeerrSession(session)
            seerrAsked = nil
            let stamp = stampAfter(max(config.seerrChangedAt, kind == .plex ? 0 : config[kind].changedAt))
            update {
                $0.seerrURL = baseURL
                $0.seerrHomeURL = homeURL
                $0.seerrKind = kind.label
                $0.seerrChangedAt = stamp
                // The session travels with that server's sign-in.
                if kind != .plex { $0[kind].changedAt = stamp }
            }
            seerrReach.answered()
            if !shared { recordSeerr() }
            if config.notifyReady { Task { await MediaRequestBackground.requestPermission() } }
            await refreshDiscover()
            return true
        }
    }

    /// What the last request server said: another one, or none, says its own.
    private func forgetRequestServerAnswers() {
        discoverMovies = []
        discoverShows = []
        openRequests = []
        requestsCheckedAt = nil
        requestNames = [:]
        defaults.removeObject(forKey: scoped(Self.requestNamesKey))
    }

    private func keepSeerrSession(_ session: String) {
        seerrSession = session
        _ = KeychainHelper.save(session, for: scoped(MediaServerSecretKey.seerrSession))
        seerrSignedIn = true
    }

    private func dropSeerrSession() {
        seerrSession = nil
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.seerrSession))
        seerrSignedIn = false
    }

    /// Signs in again on the request server already connected, when its sign-in has ended.
    func renewSeerr(password: String) async {
        message = nil
        guard let kind = ServerKind.userKinds.first(where: { config.seerrVia($0) }), let main = config.seerrURL else { return }
        let profile = scope
        let result = await seerrConnector.renew(kind, password: password, urls: [config.seerrHomeURL, main].compactMap { $0 })
        guard scope == profile else { return }
        switch result {
        case .failed(let why, _): message = why
        case .connected(let session, _):
            keepSeerrSession(session)
            let stamp = stampAfter(config[kind].changedAt)
            update { $0[kind].changedAt = stamp }
            await refreshDiscover()
        }
    }

    /// Keeps a request server another device signed in to with `kind`, with no session yet: that
    /// server's sign-in may bring one, else settings asks for its password. Makes no request.
    private func adoptSeerr(_ url: String, _ kind: ServerKind) {
        dropSeerrSession()
        if url != config.seerrURL { forgetRequestServerAnswers() }
        let stamp = now()
        update { $0.seerrURL = url; $0.seerrKind = kind.label; $0.seerrChangedAt = stamp }
    }

    /// Fills in the request server's session when it was signed in to with `kind` and has none here.
    private func takeSeerrSession(_ account: SharedSetup.UserAccount, _ kind: ServerKind) {
        guard let session = account.seerrSession, config.seerrVia(kind), seerrSession == nil else { return }
        keepSeerrSession(session)
    }

    func disconnectSeerr(record: Bool = true) {
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.seerrSession))
        seerrSession = nil
        seerrSignedIn = false
        let stamp = stampAfter(config.seerrChangedAt)
        seerrAsked = nil
        update { $0.seerrURL = nil; $0.seerrHomeURL = nil; $0.seerrKind = nil; $0.seerrChangedAt = stamp }
        forgetRequestServerAnswers()
        readyBoard = ReadyBoard()
        dismissedKeys = []
        saveBoard()
        if record { recordRemoved([SharedSetup.seerr]) }
    }

    /// Runs one Seerr call: the home address first when it answered lately, then the main one. A
    /// signed-out answer signs in again once.
    func seerr<T: Sendable>(_ call: @Sendable @escaping (SeerrClient, String) async -> T?) async -> T? {
        guard seerrConnected, let main = config.seerrURL else { return nil }
        let home: String? = config.seerrHomeURL.flatMap { seerrReach.worthTrying() ? $0 : nil }
        let urls = [home, main].compactMap { $0 }
        for (i, url) in urls.enumerated() {
            let client = SeerrClient(transport: transport, baseURL: url)
            if i == 0 && home != nil {
                guard await client.reachable() else {
                    // Left meanwhile: that says nothing about the home address.
                    if Task.isCancelled { return nil }
                    seerrReach.silent()
                    continue
                }
                seerrReach.answered()
            }
            guard let session = await sessionFor(client) else { continue }
            if let result = await call(client, session) { return result }
            if await client.signedOut(session: session) {
                // A password is never kept, so settings asks for it again.
                if !config.seerrViaPlex { dropSeerrSession(); return nil }
                // Dropped from the Keychain too, or it would be read back.
                dropSeerrSession()
                if let fresh = await sessionFor(client), let result = await call(client, fresh) { return result }
            }
        }
        return nil
    }

    private func sessionFor(_ client: SeerrClient) async -> String? {
        if let s = seerrSession { return s }
        // The Keychain may have been locked when the app started in the background.
        if let kept = KeychainHelper.load(key: scoped(MediaServerSecretKey.seerrSession)) {
            seerrSession = kept
            seerrSignedIn = true
            return kept
        }
        // Only one signed in to with Plex signs in again on its own.
        guard config.seerrViaPlex, let token = plexAccountToken else { return nil }
        let profile = scope
        guard case .ok(let session) = await client.signIn(plexToken: token) else { return nil }
        // Another profile took over while the request server answered: the session is not its.
        guard scope == profile else { return nil }
        keepSeerrSession(session)
        return session
    }

    func posterURL(tmdbPath: String?) -> URL? {
        tmdbPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w342\($0)") }
    }

    // MARK: Discover

    func refreshDiscover() async {
        // A child's profile sees no request server rows, so none are read for it.
        guard mayRequest, !discoverLoading else { return }
        discoverLoading = true
        defer { discoverLoading = false }
        let profile = scope
        let movieRows = await discoverRows([("Trending Movies", .trending), ("Popular Movies", .popularMovies), ("Upcoming Movies", .upcomingMovies)], movies: true)
        let showRows = await discoverRows([("Trending TV Shows", .trending), ("Popular TV Shows", .popularShows), ("Upcoming TV Shows", .upcomingShows)], movies: false)
        // Nothing answered, or the page asking went away: the rows shown stay.
        guard scope == profile, !(movieRows.isEmpty && showRows.isEmpty) else { return }
        discoverMovies = movieRows
        discoverShows = showRows
    }

    private func discoverRows(_ spec: [(String, SeerrList)], movies: Bool) async -> [DiscoverRow] {
        var out: [DiscoverRow] = []
        for (title, list) in spec {
            let page: SeerrPage? = await seerr { c, s in await c.list(list, session: s) }
            let items = (page?.items ?? []).filter { $0.isMovie == movies }
            if !items.isEmpty { out.append(DiscoverRow(id: title, title: title, items: items)) }
        }
        return out
    }

    func search(_ query: String) async -> [SeerrTitle] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        let page: SeerrPage? = await seerr { c, s in await c.search(q, session: s) }
        return page?.items ?? []
    }

    /// Up to five pages from a studio or network.
    func titles(of brand: Brand) async -> [SeerrTitle] {
        var all: [SeerrTitle] = []
        for number in 1...5 {
            let page: SeerrPage? = await seerr { c, s in await c.byBrand(brand, session: s, page: number) }
            guard let page else { break }
            all += page.items.filter { $0.isMovie == brand.isStudio }
            if number >= page.totalPages { break }
        }
        var seen = Set<Int>()
        return all.filter { seen.insert($0.tmdbId).inserted }
    }

    /// What people who watched the same things went on to, leaving out what is already there.
    func suggestions(movies: Bool) async -> [SeerrTitle] {
        guard mayRequest else { return [] }
        let library = movies ? plexMovies : plexShows
        let watched = library.filter { $0.viewCount > 0 || $0.viewOffsetMs > 0 }
            .sorted { $0.lastViewedAt > $1.lastViewedAt }
        var lists: [[SeerrTitle]] = []
        for id in watched.compactMap({ $0.tmdbId.flatMap(Int.init) }).prefix(5) {
            let page: SeerrPage? = await seerr { c, s in await c.recommendations(tmdbId: id, isMovie: movies, session: s) }
            if let page { lists.append(page.items.filter { $0.isMovie == movies }) }
        }
        let owned = Set(library.compactMap { $0.tmdbId.flatMap(Int.init) })
        return Suggestions.rank(lists, owned: owned, max: 20)
    }

    /// Movies tagged with `keyword`.
    func titles(keyword: String) async -> [SeerrTitle] {
        guard seerrConnected, let id: Int = await seerr({ c, s in await c.keywordId(keyword, session: s) }) else { return [] }
        let page: SeerrPage? = await seerr { c, s in await c.movies(keywordId: id, session: s) }
        return page?.items ?? []
    }

    /// What the request server recommends after each of `seeds` (TMDB ids), one list per title.
    func recommendations(seeds: [Int], movies: Bool) async -> [[SeerrTitle]] {
        guard mayRequest else { return [] }
        var lists: [[SeerrTitle]] = []
        for id in seeds {
            let page: SeerrPage? = await seerr { c, s in await c.recommendations(tmdbId: id, isMovie: movies, session: s) }
            if let page { lists.append(page.items.filter { $0.isMovie == movies }) }
        }
        return lists
    }

    /// Movies tagged with each of `keywords`, one list per keyword; a keyword the server does not
    /// know adds nothing.
    func tagged(keywords: [String]) async -> [[SeerrTitle]] {
        guard mayRequest else { return [] }
        var lists: [[SeerrTitle]] = []
        for word in keywords {
            guard let id: Int = await seerr({ c, s in await c.keywordId(word, session: s) }) else { continue }
            let page: SeerrPage? = await seerr { c, s in await c.movies(keywordId: id, session: s) }
            lists.append((page?.items ?? []).filter(\.isMovie))
        }
        return lists
    }

    /// The studio or network a search names: a built-in one, or for movies any studio the
    /// request server knows by that exact name.
    func brandNamed(_ query: String, movies: Bool) async -> Brand? {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mayRequest, name.count >= 3 else { return nil }
        if let known = Brand.named(name, movies: movies) { return known }
        guard movies, let id: Int = await seerr({ c, s in await c.companyId(name, session: s) }) else { return nil }
        return Brand(id: id, label: name, isStudio: true)
    }

    /// What the server added in the last month, as the movie or show to open. Nil when no server
    /// answered, so the row shown stays; empty with no server set up, so the row goes. A read every
    /// server answered stands five minutes for the same profile, servers and recent additions, so
    /// opening the tab again asks nothing; `force` (pull to refresh) always asks.
    func newArrivals(movies: Bool, force: Bool = false) async -> [(item: ServerItem, label: String)]? {
        let tags = setUpTags
        guard !tags.isEmpty else { arrivalsRead = [:]; return [] }
        let key = "\(scope)|\(tags)|\(recentlyAdded.map(\.ratingKey))"
        if !force, let last = arrivalsRead[movies], last.key == key, Date().timeIntervalSince(last.at) < 5 * 60 { return last.rows }
        var added: [String: [ServerItem]] = [:]
        await ServerLibraryReader.each(tags, session: { [weak self] in await self?.session(tag: $0) }) { server in
            await ServerLibraryReader.arrivals(server, movies: movies)
        } take: { tag, items in
            added[tag] = items
        }
        guard !added.isEmpty, key.hasPrefix("\(scope)|") else { return nil }
        let rows = library.arrivals(added, movies: movies, nowSec: now(), max: 20)
        // A server that did not answer is asked again next time, not after five minutes.
        if added.count == tags.count { arrivalsRead[movies] = (key, Date(), rows) } else { arrivalsRead[movies] = nil }
        return rows
    }

    func detail(tmdbId: Int, isMovie: Bool) async -> SeerrDetail? {
        await seerr { c, s in await c.detail(tmdbId: tmdbId, isMovie: isMovie, session: s) }
    }

    /// The request server's id for a playlist title that carries none: found by name and year, and
    /// only when exactly one result fits.
    func findTmdbId(isMovie: Bool, title: String, year: Int?) async -> Int? {
        let clean = LibraryTitle.clean(title)
        let results = await search(title)
        let hits = results.filter { $0.isMovie == isMovie && LibraryTitle.clean($0.title) == clean && (year == nil || $0.year == year) }
        return hits.count == 1 ? hits[0].tmdbId : nil
    }

    func request(tmdbId: Int, isMovie: Bool, seasons: [Int]?) async -> SeerrRequestResult {
        guard mayRequest else { return .failed }
        let result: SeerrRequestResult? = await seerr { c, s in
            let answer = await c.request(tmdbId: tmdbId, isMovie: isMovie, seasons: seasons, session: s)
            // Nil lets `seerr` sign in again and send the request once more.
            return answer == .signedOut ? nil : answer
        }
        if result == .sent { Task { await refreshRequests(force: true) } }
        // Not signed in any more: settings asks for the password again.
        return result ?? (seerrSignedIn ? .failed : .signedOut)
    }

    // MARK: Requests

    /// Asks the server where this person's requests stand. Quick repeat calls are skipped.
    func refreshRequests(force: Bool = false) async {
        guard seerrConnected else { return }
        if !force, let t = requestsCheckedAt, Date().timeIntervalSince(t) < 20 { return }
        requestsCheckedAt = Date()
        let profile = scope
        let fetched: [SeerrRequestItem]? = await seerr { c, s in await c.myRequests(session: s) }
        guard scope == profile else { return }
        // Not read: the next look asks again rather than after 20 seconds.
        guard let items = fetched else { requestsCheckedAt = nil; return }
        let waited = readyBoard.waiting
        var states: [(item: SeerrRequestItem, state: RequestState)] = []
        for item in items {
            let key = requestKey(tmdbId: item.tmdbId, isMovie: item.isMovie)
            let state = RequestRules.state(requestStatus: item.status, media: item.media, downloading: item.download != nil,
                                           onServer: tmdbOnServer[key] != nil, seasonsDone: item.seasonsDone)
            // Long here and never waited for on this device: nothing shows it, so its page is not read.
            if state == .ready && !waited.contains(key) { continue }
            states.append((item, state))
        }
        let names = await requestTitles(states.map(\.item))
        // Another profile took over while the request server answered.
        guard scope == profile else { return }
        var open: [OpenRequest] = []
        var unread = Set<String>()
        for (item, state) in states {
            let key = requestKey(tmdbId: item.tmdbId, isMovie: item.isMovie)
            guard let title = names[key] else { unread.insert(key); continue }
            open.append(OpenRequest(title: title, state: state, percent: item.download?.percent, finishesAt: item.download?.finishesAt))
        }
        let result = RequestRules.update(board: readyBoard, requests: open, playedAtMs: tmdbOnServer, nowMs: nowMs(), unread: unread)
        var board = result.board
        board.notOnServerChecks = RequestPolling.count(readyBoard.notOnServerChecks ?? [:], requests: open)
        readyBoard = board
        dismissedKeys = Set(board.dismissed)
        saveBoard()
        keepRequestNames(Set(items.map { requestKey(tmdbId: $0.tmdbId, isMovie: $0.isMovie) }))
        openRequests = RequestRules.shown(open, board: board)
        if config.notifyReady, !result.newlyReady.isEmpty { announce(result.newlyReady) }
        MediaRequestBackground.update()
    }

    /// In the app: a banner. Outside it (iPhone and iPad): a notification.
    private func announce(_ titles: [RequestedTitle]) {
        if UIApplication.shared.applicationState == .active {
            readyBanner = titles.first
        } else {
            MediaRequestBackground.notify(titles)
            readyBanner = titles.first
        }
    }

    func dismissRequest(key: String) {
        readyBoard = RequestRules.dismiss(readyBoard, key: key)
        dismissedKeys.insert(key)
        saveBoard()
        openRequests.removeAll { $0.title.key == key && (RequestRules.isClearable($0.state) || $0.state == .ready) }
    }

    /// A request carries no name, so each title's page is read once and kept across launches. Read a
    /// few at a time, not one after another. Keyed by request key; a title not read is missing.
    private func requestTitles(_ items: [SeerrRequestItem]) async -> [String: RequestedTitle] {
        let profile = scope
        var names: [String: RequestedTitle] = [:]
        var unknown: [SeerrRequestItem] = []
        for item in items {
            let key = requestKey(tmdbId: item.tmdbId, isMovie: item.isMovie)
            if let n = requestNames[key] { names[key] = n } else if !unknown.contains(where: { $0.tmdbId == item.tmdbId && $0.isMovie == item.isMovie }) { unknown.append(item) }
        }
        for start in stride(from: 0, to: unknown.count, by: 6) {
            let batch = unknown[start..<min(start + 6, unknown.count)]
            await withTaskGroup(of: RequestedTitle?.self) { group in
                for item in batch {
                    group.addTask {
                        guard let d = await self.detail(tmdbId: item.tmdbId, isMovie: item.isMovie) else { return nil }
                        return RequestedTitle(tmdbId: item.tmdbId, isMovie: item.isMovie, title: d.title.title, year: d.title.year,
                                              posterPath: d.title.posterPath)
                    }
                }
                for await title in group {
                    if let title { names[title.key] = title }
                }
            }
        }
        // Another profile took over while the pages were read: its names are not these.
        guard scope == profile else { return names }
        for (key, title) in names where requestNames[key] == nil { requestNames[key] = title }
        return names
    }

    /// Keeps the names of the requests the server still lists, for the next launch.
    private func keepRequestNames(_ listed: Set<String>) {
        let kept = requestNames.filter { listed.contains($0.key) }
        requestNames = kept
        let data = try? JSONEncoder().encode(kept)
        if defaults.data(forKey: scoped(Self.requestNamesKey)) != data { defaults.set(data, forKey: scoped(Self.requestNamesKey)) }
    }

    /// The app opened or came back to the front: look again.
    func appBecameActive() async {
        // Shared setup a server did not answer for when it came in.
        await retryUnapplied()
        if serverConnected {
            await sendPending()
            if libraryLoaded { await refreshContinue() }
        }
        guard seerrConnected, mayWorkInBackground else { return }
        if !pollWaiting.isEmpty || openRequests.isEmpty { await refreshRequests() }
    }

    // MARK: Shared setup (Dispatcharr Sync `mediaServers` category)

    /// The shared setup this device would send.
    func sharedDocument() -> SharedSetup.Doc { MediaSharedStore.current() }

    private func recordPlex() {
        guard scope.isEmpty, let id = config.plexServerId else { return }
        let value = SharedSetup.Plex(serverId: id, serverName: config.plexServerName ?? "",
                                     libraries: config.plexLibraries.map { Set($0) })
        MediaSharedStore.record(part: SharedSetup.plex, value: SharedSetup.plexEntry(value, changedAt: now()))
    }

    private func recordSeerr() {
        guard scope.isEmpty, let url = config.seerrURL else { return }
        // One time for both: a kind older than the address was written for another request server.
        let stamp = now()
        MediaSharedStore.record(part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: url, changedAt: stamp))
        guard let kind = config.seerrKind else { return }
        MediaSharedStore.record(part: SharedSetup.seerrSignIn, value: SharedSetup.seerrSignInEntry(kind: kind, changedAt: stamp))
    }

    private func recordServer(_ kind: ServerKind) {
        guard scope.isEmpty, let id = config[kind].serverId else { return }
        let value = SharedSetup.Plex(serverId: id, serverName: config[kind].serverName ?? "",
                                     libraries: config[kind].libraries.map { Set($0) })
        MediaSharedStore.record(part: SharedSetup.part(kind), value: SharedSetup.plexEntry(value, changedAt: now()))
    }

    private func recordRemoved(_ parts: [String]) {
        guard scope.isEmpty else { return }
        for part in parts { MediaSharedStore.record(part: part, value: SharedSetup.removedEntry(changedAt: now())) }
    }

    /// Whether settings that came from another device are waiting for a Plex sign-in here.
    var needsSignInToFinish: Bool {
        let doc = MediaSharedStore.stored()
        return plexAccountToken == nil && SharedSetup.plexOf(doc) != nil
    }

    // MARK: Each profile's Plex sign-in (sent under that profile's Dispatcharr user)

    /// What the active profile sends over `base`, the server's copy: its own Plex sign-in, and for
    /// the default profile the shared setup too. nil when there is nothing.
    func outgoingShared(base: SharedSetup.Doc, isBase: Bool) -> SharedSetup.Doc? {
        var doc = base
        if isBase { doc = SharedSetup.merge(doc, sharedDocument()) }
        if let part = outgoingAccount(isBase: isBase) {
            doc = SharedSetup.with(doc, part: SharedSetup.plexAccount, value: part)
        }
        return doc.isEmpty ? nil : doc
    }

    /// The default profile carries the shared sign-in; another carries one only while each has its own.
    private func outgoingAccount(isBase: Bool) -> SharedSetup.Doc? {
        rescope()
        guard isBase || perProfile else { return nil }
        let at = config.plexChangedAt
        // A Keychain that cannot be read now is no sign-out.
        guard let token = plexAccountToken else { return SharedSetup.signOutPart(at: at, signedIn: config.plexAccountName != nil) }
        let account = SharedSetup.Account(token: token, name: config.plexAccountName ?? "Plex",
                                          hasPass: config.plexAccountHasPass, serverId: config.plexServerId,
                                          libraries: config.plexLibraries.map { Set($0) })
        return SharedSetup.accountEntry(account, changedAt: at)
    }

    /// What came of taking in synced data: whether this device should send its own back, and whether
    /// the same data must be read again because plex.tv did not answer about the account.
    struct SyncReceived: Equatable {
        var sendBack = false
        var tryAgain = false
    }

    /// Takes in a profile's data from Dispatcharr Sync.
    func receiveSync(_ remote: SharedSetup.Doc, isBase: Bool) async -> SyncReceived {
        rescope()
        var newer = false
        if isBase { newer = await receiveShared(remote) }
        guard let part = remote[SharedSetup.plexAccount] as? SharedSetup.Doc else {
            return SyncReceived(sendBack: newer || (isBase && outgoingAccount(isBase: true) != nil))
        }
        let account = await receiveAccount(part, isBase: isBase)
        return SyncReceived(sendBack: newer || account.sendBack, tryAgain: account.tryAgain)
    }

    private func receiveAccount(_ part: SharedSetup.Doc, isBase: Bool) async -> SyncReceived {
        let incoming = SharedSetup.account(part)
        if !isBase && !perProfile {
            // Only a sign-in from a device with separate accounts can be here.
            guard incoming != nil,
                  SharedSetup.flag(MediaSharedStore.stored(), part: SharedSetup.perProfile) != false else { return SyncReceived() }
            setPerProfile(true, record: false)
        }
        let localAt = config.plexChangedAt
        let remoteAt = SharedSetup.changedAt(part)
        let token = plexAccountToken
        guard remoteAt > localAt || (token == nil && localAt == 0) else { return SyncReceived(sendBack: localAt > remoteAt) }
        guard let account = incoming else {
            if token != nil && SharedSetup.isSignOut(part) { signOutPlexQuietly(at: remoteAt) }
            return SyncReceived()
        }
        let profile = scope
        var server: PlexServer?
        let changed = token != account.token || config.plexServerId != account.serverId
        if changed, let id = account.serverId {
            // The server's addresses are asked of Plex; without an answer the next pull tries again
            // (the data is not counted as read). A token plex.tv refuses is an answer: asking again
            // on every pull would never end.
            switch await plexClient.serverList(token: account.token) {
            case .unanswered: return SyncReceived(tryAgain: true)
            case .refused: return SyncReceived()
            case .servers(let servers):
                guard let found = servers.first(where: { $0.id == id }) else { return SyncReceived() }
                server = found
            }
        }
        // The profile may have been switched while Plex was answering.
        guard scope == profile, plexAccountToken == token else { return SyncReceived(tryAgain: true) }
        if changed {
            if token != nil { signOutPlexQuietly(at: remoteAt) } else { accountEnds(.plex) }
            _ = KeychainHelper.save(account.token, for: scoped(MediaServerSecretKey.plexAccount))
            update {
                $0.plexAccountName = account.name
                $0.plexAccountHasPass = account.hasPass
            }
            if let server { await chooseServer(server, stamp: remoteAt, shared: true) }
            guard scope == profile else { return SyncReceived() }
        }
        let libs: [String]? = account.libraries.map { Array($0).sorted() }
        if libs != config.plexLibraries {
            update { $0.plexLibraries = libs }
            Task { await reloadLibrary(changed: true) }
        }
        update { $0.plexChangedAt = remoteAt }
        // The request server signs in with the Plex account, so it waits for one.
        await applyAll(MediaSharedStore.stored(), parts: [SharedSetup.seerr])
        return SyncReceived()
    }

    // MARK: Each profile's other sign-ins (`mediaServerAccounts`, a category older apps do not read)

    /// What the active profile sends over `base`, the server's copy. nil when there is nothing.
    func outgoingAccounts(base: SharedSetup.Doc, isBase: Bool) -> SharedSetup.Doc? {
        var doc = base
        for kind in ServerKind.userKinds {
            if let part = outgoingAccount(kind, isBase: isBase) { doc = SharedSetup.with(doc, part: SharedSetup.accountPart(kind), value: part) }
        }
        return doc.isEmpty ? nil : doc
    }

    private func outgoingAccount(_ kind: ServerKind, isBase: Bool) -> SharedSetup.Doc? {
        rescope()
        guard isBase || perProfile else { return nil }
        let here = config[kind]
        guard let server = here.serverId, let user = here.userId else {
            return here.changedAt > 0 ? SharedSetup.removedEntry(changedAt: here.changedAt) : nil
        }
        // A Keychain that cannot be read now is no sign-out.
        guard let signIn = self.signIn(kind) else { return nil }
        let account = SharedSetup.UserAccount(
            token: signIn.token, userId: user, userName: here.userName ?? "", serverId: server,
            serverName: here.serverName ?? kind.label, address: signIn.address,
            libraries: here.libraries.map { Set($0) }, seerrSession: config.seerrVia(kind) ? seerrSession : nil)
        return SharedSetup.userAccountEntry(account, changedAt: here.changedAt)
    }

    /// Takes in a profile's sign-ins. True when this device should send its own back.
    func receiveAccounts(_ remote: SharedSetup.Doc, isBase: Bool) async -> Bool {
        var newer = false
        for kind in ServerKind.userKinds {
            guard let part = remote[SharedSetup.accountPart(kind)] as? SharedSetup.Doc else {
                newer = newer || outgoingAccount(kind, isBase: isBase) != nil
                continue
            }
            let mine = await receiveAccount(part, kind, isBase: isBase)
            newer = newer || mine
        }
        return newer
    }

    private func receiveAccount(_ part: SharedSetup.Doc, _ kind: ServerKind, isBase: Bool) async -> Bool {
        rescope()
        let account = SharedSetup.userAccount(part, kind)
        if !isBase && !perProfile {
            // Only a sign-in from a device with separate accounts can be here.
            guard account != nil,
                  SharedSetup.flag(MediaSharedStore.stored(), part: SharedSetup.perProfile) != false else { return false }
            setPerProfile(true, record: false)
        }
        let here = config[kind]
        let remoteAt = SharedSetup.changedAt(part)
        guard SharedSetup.takes(remoteAt: remoteAt, localAt: here.changedAt, signedInHere: here.connected) else {
            // A request session the other device has and this one lost is still worth taking.
            if let account { takeSeerrSession(account, kind) }
            return here.changedAt > remoteAt
        }
        guard let account else {
            if here.connected, SharedSetup.isSignOut(part) { signOut(kind, stamp: remoteAt, record: false) }
            return false
        }
        let libraries: [String]? = account.libraries.map { $0.sorted() }
        if let mine = signIn(kind), mine.token == account.token, mine.address == account.address, here.serverId == account.serverId {
            update { $0[kind].libraries = libraries; $0[kind].changedAt = remoteAt }
            libraryReadAt = .distantPast
        } else {
            adopt(kind, UserServer(id: account.serverId, name: account.serverName, address: account.address),
                  UserSignIn(token: account.token, userId: account.userId, userName: account.userName, serverId: account.serverId),
                  libraries: libraries, stamp: remoteAt)
        }
        // A request server signed in to with this server waits for its sign-in.
        let doc = MediaSharedStore.stored()
        if SharedSetup.seerrKind(doc) == kind.label, !SharedSetup.isRemoved(doc, part: SharedSetup.seerr) {
            await applyAll(doc, parts: [SharedSetup.seerr])
        }
        takeSeerrSession(account, kind)
        return false
    }

    /// Takes in a document from another device and applies the parts that changed. Never signs
    /// anyone in: with no Plex sign-in the settings wait, and settings says "Sign in to finish".
    /// Returns true when this device holds something newer than `remote`, which should be sent back.
    func receiveShared(_ remote: SharedSetup.Doc) async -> Bool {
        let before = sharedDocument()
        // A sign-in is never kept here: it is stored in the Keychain only.
        var arriving = remote
        arriving[SharedSetup.plexAccount] = nil
        for kind in ServerKind.userKinds { arriving[SharedSetup.accountPart(kind)] = nil }
        let merged = SharedSetup.merge(before, arriving)
        if !SharedSetup.equal(MediaSharedStore.stored(), merged) { MediaSharedStore.save(merged) }
        let changed = MediaSharedStore.changedParts(before: before, after: merged)
        if !changed.isEmpty || !unapplied.isEmpty { await applyAll(merged, parts: changed) }
        return !SharedSetup.equal(merged, arriving)
    }

    private var unapplied: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.unappliedKey) ?? []) }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: Self.unappliedKey) } else { defaults.set(newValue.sorted(), forKey: Self.unappliedKey) }
        }
    }

    /// Applies `parts` and what an earlier try left over, and keeps what a server that did not
    /// answer held up for the next data or pull (`retryUnapplied`). What is left over is the shared
    /// setup's, so a profile's own account keeps nothing.
    private func applyAll(_ doc: SharedSetup.Doc, parts: Set<String>) async {
        guard scope.isEmpty else {
            _ = await applyShared(doc, parts: parts)
            return
        }
        let before = unapplied
        // A part removed since has nothing left to apply.
        let left = await applyShared(doc, parts: parts.union(before.filter { !SharedSetup.isRemoved(doc, part: $0) }))
        // Another profile may have taken over while a server answered; what is left stays the default's.
        if scope.isEmpty, left != before { unapplied = left }
    }

    /// Tries again what an earlier document asked for and a server that did not answer then held up:
    /// the merged document was already saved, so the same data never asks again by itself.
    func retryUnapplied() async {
        rescope()
        guard scope.isEmpty, !unapplied.isEmpty else { return }
        await applyAll(MediaSharedStore.stored(), parts: [])
    }

    /// After signing in here: take up what was waiting for that server's sign-in. The request
    /// server waits for the one it signs in with.
    func applyWaitingSetup(_ kind: ServerKind) async {
        guard scope.isEmpty else { return }
        let doc = MediaSharedStore.stored()
        var waiting: Set<String> = [SharedSetup.part(kind)]
        if (SharedSetup.seerrKind(doc) ?? ServerKind.plex.label) == kind.label { waiting.insert(SharedSetup.seerr) }
        let parts = waiting.filter { !SharedSetup.isRemoved(doc, part: $0) }
        if !parts.isEmpty { await applyAll(doc, parts: parts) }
    }

    /// Applies the parts named; returns the ones a server that did not answer held up.
    /// Nothing here is recorded as a change made on this device: each call that would record says
    /// so (`record: false`, `shared: true`), so a change the person makes meanwhile still is.
    private func applyShared(_ doc: SharedSetup.Doc, parts: Set<String>) async -> Set<String> {
        var left = Set<String>()
        if parts.contains(SharedSetup.perProfile), let on = SharedSetup.flag(doc, part: SharedSetup.perProfile),
           on != perProfile {
            setPerProfile(on, record: false)
        }
        if parts.contains(SharedSetup.plex) {
            let answered = await applySharedPlex(doc)
            if !answered { left.insert(SharedSetup.plex) }
        }
        for kind in ServerKind.userKinds where parts.contains(SharedSetup.part(kind)) { applySharedServer(doc, kind) }
        if parts.contains(SharedSetup.seerr) || parts.contains(SharedSetup.seerrSignIn) {
            let answered = await applySharedSeerr(doc)
            if !answered { left.insert(SharedSetup.seerr) }
        }
        // "Notify Me When Ready" and playlist reporting stay per device.
        return left
    }

    /// False when plex.tv did not answer, so it is tried again.
    private func applySharedPlex(_ doc: SharedSetup.Doc) async -> Bool {
        if SharedSetup.isRemoved(doc, part: SharedSetup.plex) {
            if plexAccountToken != nil && config.plexServerId != nil {
                let at = (doc[SharedSetup.plex] as? SharedSetup.Doc).map { SharedSetup.changedAt($0) } ?? now()
                signOutPlexQuietly(at: at)
            }
            return true
        }
        guard let token = plexAccountToken, let wanted = SharedSetup.plexOf(doc) else { return true }
        if config.plexServerId != wanted.serverId {
            let profile = scope
            let list = await plexClient.serverList(token: token)
            guard scope == profile, plexAccountToken == token else { return false }
            // No answer is tried again; a refused token is not, it waits for a new sign-in.
            guard case .servers(let servers) = list else { return list == .refused }
            // Only a server this account can see is taken. It keeps its time: it is no change made here.
            guard let server = servers.first(where: { $0.id == wanted.serverId }) else { return true }
            await chooseServer(server, stamp: config.plexChangedAt, shared: true)
            guard scope == profile else { return false }
        }
        let libs: [String]? = wanted.libraries.map { Array($0).sorted() }
        if libs != config.plexLibraries {
            update { $0.plexLibraries = libs }
            Task { await reloadLibrary(changed: true) }
        }
        return true
    }

    /// Only the libraries of the same server are taken; the sign-in comes by itself (`receiveAccounts`).
    private func applySharedServer(_ doc: SharedSetup.Doc, _ kind: ServerKind) {
        guard config[kind].connected else { return }
        let name = SharedSetup.part(kind)
        if SharedSetup.isRemoved(doc, part: name) {
            let at = (doc[name] as? SharedSetup.Doc).map { SharedSetup.changedAt($0) } ?? now()
            signOut(kind, stamp: at, record: false)
            return
        }
        guard let wanted = SharedSetup.serverOf(doc, kind), wanted.serverId == config[kind].serverId else { return }
        let libs: [String]? = wanted.libraries.map { $0.sorted() }
        if libs != config[kind].libraries {
            update { $0[kind].libraries = libs }
            Task { await reloadLibrary(changed: true) }
        }
    }

    /// False when the request server did not answer, so it is tried again.
    private func applySharedSeerr(_ doc: SharedSetup.Doc) async -> Bool {
        if SharedSetup.isRemoved(doc, part: SharedSetup.seerr) {
            if config.seerrConnected { disconnectSeerr(record: false) }
            return true
        }
        guard let url = SharedSetup.seerrURL(doc) else { return true }
        let said = SharedSetup.seerrKind(doc)
        guard SharedSetup.changesSeerr(url: url, kind: said, fromURL: config.seerrURL, kind: config.seerrKind) else { return true }
        // A kind this version does not know waits for an update: Plex would only be refused.
        guard let kind = said.map({ ServerKind(rawValue: $0) }) ?? .plex else { return true }
        if kind != .plex {
            // The session comes with that server's sign-in, else settings asks for its password.
            // Plex is never tried.
            if config[kind].connected { adoptSeerr(url, kind) }
            return true
        }
        guard plexAccountToken != nil else { return true }
        // The home address stays: it is per device and not shared.
        return await connectSeerr(address: url, home: config.seerrHomeURL ?? "", shared: true)
    }

    /// `stamp`: when the sign-out was made, on whichever device. Never 0: an older sign-in from
    /// elsewhere would then come back.
    private func signOutPlexQuietly(at stamp: Int64) {
        accountEnds(.plex)
        let keepsSeerr = config.seerrURL != nil && !config.seerrViaPlex
        if !keepsSeerr { disconnectSeerr(record: false) }
        _ = KeychainHelper.delete(scoped(MediaServerSecretKey.plexAccount))
        keepServerToken(nil)
        update {
            $0.clearPlex()
            $0.plexChangedAt = stamp
            if !keepsSeerr { $0.seerrChangedAt = 0 }
        }
        resetLink()
        plexWatch = []
        plexWatchLoaded = false
        serversToPick = []
        forgetTitles(of: ServerRef.plexTag)
    }
}

// MARK: iCloud (the Android app carries the same setup in a Google Drive file of its own)

extension MediaServerManager {
    /// The shared setup in iCloud key-value storage. Never holds a sign-in.
    static let iCloudKey = "mediaServers.v1"
    /// The default profile's Plex sign-in, in iCloud Keychain, only with credential sync on.
    private static let iCloudSignInKey = "mediaServer.iCloudPlexSignIn.v1"
    /// Its other sign-ins, the same way, under names of their own that older apps never read.
    private static func iCloudKey(_ kind: ServerKind) -> String { "mediaServer.iCloud\(kind.label)SignIn.v1" }

    private static func decodeDoc(_ text: String?) -> SharedSetup.Doc? {
        guard let data = text?.data(using: .utf8),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? SharedSetup.Doc else { return nil }
        return doc
    }

    private static func encodeDoc(_ doc: SharedSetup.Doc) -> String? {
        guard JSONSerialization.isValidJSONObject(doc),
              let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Sends this device's setup to iCloud, merged part by part with what is there, so two devices
    /// never undo each other. iCloud carries the default profile only.
    func pushToICloud(credentials: Bool) {
        guard activeProfileToken.isEmpty else { return }
        let store = NSUbiquitousKeyValueStore.default
        let remote = Self.decodeDoc(store.string(forKey: Self.iCloudKey))
        if credentials, let accounts = outgoingAccounts(base: [:], isBase: true) {
            for kind in ServerKind.userKinds {
                if let part = accounts[SharedSetup.accountPart(kind)] as? SharedSetup.Doc { Self.pushSignIn(part, key: Self.iCloudKey(kind)) }
            }
        }
        guard var doc = outgoingShared(base: remote ?? [:], isBase: true) else { return }
        let account = doc[SharedSetup.plexAccount] as? SharedSetup.Doc
        doc[SharedSetup.plexAccount] = nil
        if !doc.isEmpty, remote.map({ !SharedSetup.equal($0, doc) }) ?? true, let text = Self.encodeDoc(doc) {
            store.set(text, forKey: Self.iCloudKey)
            debugLog("[MEDIA-SYNC] iCloud: setup sent")
        }
        // The sign-in goes only with credential sync on.
        if credentials, let account { Self.pushSignIn(account, key: Self.iCloudSignInKey) }
    }

    /// Puts one sign-in in iCloud Keychain, never over a newer one.
    private static func pushSignIn(_ account: SharedSetup.Doc, key: String) {
        guard let text = encodeDoc(account) else { return }
        let there = KeychainHelper.load(key: key, synchronizable: true)
        guard there != text else { return }
        if let old = decodeDoc(there), SharedSetup.changedAt(old) > SharedSetup.changedAt(account) { return }
        _ = KeychainHelper.save(text, for: key, synchronizable: true)
    }

    /// Takes in the setup another device put in iCloud. A Plex sign-in is taken only with
    /// credential sync on; without one the settings wait for a sign-in here.
    func pullFromICloud(credentials: Bool) async {
        guard activeProfileToken.isEmpty else { return }
        var doc = Self.decodeDoc(NSUbiquitousKeyValueStore.default.string(forKey: Self.iCloudKey)) ?? [:]
        if credentials, let part = Self.decodeDoc(KeychainHelper.load(key: Self.iCloudSignInKey, synchronizable: true)) {
            doc[SharedSetup.plexAccount] = part
        }
        var newer = false
        if !doc.isEmpty { newer = await receiveSync(doc, isBase: true).sendBack }
        for kind in ServerKind.userKinds where credentials {
            guard let part = Self.decodeDoc(KeychainHelper.load(key: Self.iCloudKey(kind), synchronizable: true)) else { continue }
            let mine = await receiveAccount(part, kind, isBase: true)
            newer = newer || mine
        }
        if newer { pushToICloud(credentials: credentials) }
    }
}

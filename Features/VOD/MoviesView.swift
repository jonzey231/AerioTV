import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
#endif

// MARK: - Authenticated Poster Image
// AsyncImage can't send auth headers. Dispatcharr's /media/ endpoints are protected,
// so we fetch with URLSession + the server's API key and cache in NSCache.

private final class AuthImageCache: @unchecked Sendable {
    static let shared = AuthImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private init() { cache.countLimit = 300 }
    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func store(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }
}

struct AuthPosterImage: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let url: URL?
    var headers: [String: String] = [:]
    /// GH #53: reports the loaded image's pixel size so callers that
    /// frame the poster (Program Info) can follow the REAL aspect ratio
    /// instead of hard-cropping landscape EPG art into a 2:3 portrait
    /// frame. nil callers (grids with uniform poster cells) are unchanged.
    var onImageLoaded: ((CGSize) -> Void)? = nil
    /// Painted until the image arrives. The Movies hero passes .clear so
    /// nothing shows through its fade while the backdrop loads.
    var placeholder: Color = .cardBackground
    /// Longest side, in pixels, the decoded bitmap is downsampled to. Grid
    /// posters draw at a few hundred points; decoding a 2000px file for
    /// each on the main thread was a scroll stutter (Logan 2026-09-03).
    var maxPixel: CGFloat = 1024

    @State private var uiImage: UIImage? = nil

    var body: some View {
        Group {
            if let img = uiImage {
                Image(uiImage: img).resizable()
            } else {
                placeholder
            }
        }
        // Keyed on url + the active effective host so a LAN/WAN probe flip
        // re-attempts covers that failed under the previous routing.
        .task(id: (url?.absoluteString ?? "") + "|" + (ChannelStore.shared.activeServer?.effectiveBaseURL ?? "")) {
            guard let url else { return }
            let key = url.absoluteString
            if let cached = AuthImageCache.shared.image(for: key) {
                uiImage = cached
                onImageLoaded?(cached.size)
                return
            }
            // A held playlist's address: no request; the placeholder stays.
            if DispatcharrRequestGate.shared.isHeldServer(url) { return }
            var req = URLRequest(url: url, timeoutInterval: 20)
            // SECURITY: attach the server's credential headers ONLY when the
            // image is on one of the configured server's OWN addresses (its
            // Server URL or Local URL). A malicious backend can return a
            // poster URL pointing at an attacker host; without this gate the
            // Dispatcharr X-API-Key / Authorization would be sent there and
            // harvested. Foreign posters (TMDB / CDN) are public and load
            // with no headers. v1.7.9 regression fix: the old check compared
            // against the SINGLE `effectiveBaseURL` host at render time, but
            // poster URLs are built at fetch time and the effective host
            // flips between local/public per TVLANProbe - dual-URL setups
            // routinely diverged, headers were withheld, and every cover
            // 401'd blank, so BOTH addresses count at any time. Matched by
            // host AND effective port, never https to http
            // (RedirectAuthPolicy): an own host on another port can be
            // another service, and an http link to an https address would
            // carry the key in cleartext. Dispatcharr serves its logo and VOD
            // image caches AllowAny (apps/vod and apps/channels api_views,
            // checked 2026-11-13), so a cover with the key withheld still
            // loads.
            let server = ChannelStore.shared.activeServer
            VODService.registerOwnHosts(server?.ownHosts ?? [])
            if let server, server.isOwnAddress(url) {
                DispatcharrHTTPGate.strippingRejectedKey(headers).forEach { req.setValue($1, forHTTPHeaderField: $0) }
            } else if !headers.isEmpty, url.host?.lowercased() != "image.tmdb.org" {
                // Diagnostics for the next covers report: one grep-able line
                // that says exactly why credentials were withheld. TMDB's
                // CDN is expected and skipped: with TMDB-first art it wrote
                // a line per poster and flooded the log (2026-09-04).
                func address(_ u: URL) -> String {
                    "\(u.scheme ?? "?")://\(u.host?.lowercased() ?? "nil"):\(RedirectAuthPolicy.effectivePort(u).map(String.init) ?? "?")"
                }
                let trusted = (server?.ownAddresses ?? []).map(address).joined(separator: ",")
                debugLog("🖼️ AuthPosterImage: headers WITHHELD at \(address(url)) trusted=\(trusted)")
            }
            // A deleted playlist's art: no request (PlaylistRevocation).
            if PlaylistRevocation.shared.isRevoked(url: url.absoluteString, apiKey: req.value(forHTTPHeaderField: "X-API-Key")) { return }
            let data: Data
            do {
                // A server's art URL can 30x to a CDN: the guard keeps the
                // headers above off any other host or port (RedirectAuthPolicy).
                let (d, resp) = try await URLSession.shared.data(for: req, delegate: RedirectAuthGuard.shared)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    debugLog("🖼️ AuthPosterImage: HTTP \(http.statusCode) host=\(url.host ?? "nil") path=\(url.path.suffix(40))")
                    return
                }
                data = d
            } catch {
                debugLog("🖼️ AuthPosterImage: FAILED host=\(url.host ?? "nil") \(error.localizedDescription)")
                return
            }
            let limit = maxPixel
            // Decode, downsample, and force-decompress OFF the main thread:
            // UIImage(data:) is lazy and would otherwise decode on first
            // draw, mid-scroll. GH #61: SVG artwork still decodes here.
            let prepared: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let raw = AerioImageDecoding.decode(data) else { return nil }
                let longest = max(raw.size.width, raw.size.height) * raw.scale
                if longest > limit {
                    let f = limit / longest
                    let target = CGSize(width: raw.size.width * raw.scale * f,
                                        height: raw.size.height * raw.scale * f)
                    if let thumb = await raw.byPreparingThumbnail(ofSize: target) { return thumb }
                }
                return await raw.byPreparingForDisplay() ?? raw
            }.value
            guard let img = prepared else { return }
            AuthImageCache.shared.store(img, for: key)
            guard !Task.isCancelled else { return }
            uiImage = img
            onImageLoaded?(img.size)
        }
    }
}

// MARK: - Movies View
struct MoviesView: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject var vodStore: VODStore
    @Query private var servers: [ServerConnection]
    @Binding var isPlaying: Bool
    @Binding var isDetailPushed: Bool
    @Binding var popRequested: Bool
    /// False while another tab is selected: both VOD tabs stay mounted in
    /// the TabView, so observers that move focus are gated on this.
    var isSelected: Bool = true
    /// Movies or TV shows: one library view, two data sources.
    var kind: VODItemType = .movie

    /// Sweep progress + screen presence (Logan 2026-09-16). The view reports
    /// whether it is actually in front of the user, which is what lets the
    /// catalog sweep drop its background pacing while the user is watching
    /// the count grow, and reads back "a sweep is running" for the header.
    @ObservedObject private var sweepActivity = VODSweepActivity.shared
    @Environment(\.scenePhase) private var scenePhase

    private var tab: AppTab { kind == .series ? .tvShows : .movies }
    private var kindString: String { kind == .series ? "series" : "movie" }
    /// WatchProgress rows that feed this tab's Continue Watching hero.
    private var progressType: String { kind == .series ? "episode" : "movie" }
    private var kindTitle: String { kind == .series ? "TV Shows" : "Movies" }
    private var kindLower: String { kind == .series ? "TV shows" : "movies" }
    private var kindIcon: String { kind == .series ? "tv" : "film.stack" }
    /// How many titles the catalog holds for this tab. The library itself
    /// is never materialized: `derived.library` is a windowed view of the
    /// catalog, and this count is what the empty / loading gates test.
    private var libraryCount: Int { kind == .series ? vodStore.seriesCount : vodStore.moviesCount }
    private var libraryCategories: [VODCategory] { kind == .series ? vodStore.seriesCategories : vodStore.movieCategories }
    private var searchResults: [VODDisplayItem] { kind == .series ? vodStore.seriesSearchResults : vodStore.movieSearchResults }
    private var isSearchingLibrary: Bool { kind == .series ? vodStore.isSearchingSeries : vodStore.isSearchingMovies }
    private var isLoadingLibrary: Bool { kind == .series ? vodStore.isLoadingSeries : vodStore.isLoadingMovies }
    private var libraryError: String? { kind == .series ? vodStore.seriesError : vodStore.moviesError }
    private var hasLoadedLibrary: Bool { kind == .series ? vodStore.hasLoadedSeries : vodStore.hasLoadedMovies }
    /// True while this tab's catalog sweep is still walking the provider, so
    /// the header can say "Updating" and the user knows the count is still
    /// growing (Android parity, Logan 2026-09-16). Only shown once there is
    /// something on screen: with an empty library the full LoadingView is
    /// already saying the same thing. `isRefilling*` covers the sweep the
    /// store itself is running; `VODSweepActivity` covers the scheduled one
    /// that has not started yet (the series sweep waits for the movie sweep).
    private var isUpdatingLibrary: Bool {
        guard libraryCount > 0 else { return false }
        let refilling = kind == .series ? vodStore.isRefillingSeries : vodStore.isRefillingMovies
        return refilling || sweepActivity.isActive(kind)
    }
    /// Background TMDB art pass over the library once a sweep completes
    /// (hero titles first so the carousel gets its art immediately).
    private func enrichArt() {
        guard hasLoadedLibrary, let key = vodStore.catalogKey else { return }
        TMDBArtCache.shared.enrichCatalog(playlistKey: key, isMovie: kind == .movie,
                                          priority: heroPages.filter { !$0.plexOnly }.map(\.item))
    }
    /// Tell the sweep whether this tab is really in front of the user.
    private func reportScreenPresence() {
        VODSweepActivity.shared.setOnScreen(kind, isSelected && scenePhase == .active)
    }
    private func applyPendingDerived() {
        guard let p = pendingDerived else { return }
        pendingDerived = nil
        // Only if nothing newer has been requested since it was computed.
        if p.key == libraryKey {
            derived = p.value
            listedCatalog = p.key.catalogKey
        }
    }

    private func searchLibrary(_ query: String, providerID: Int?) {
        if kind == .series {
            vodStore.searchSeries(query: query, servers: servers, providerID: providerID)
        } else {
            vodStore.searchMovies(query: query, servers: servers, providerID: providerID)
        }
    }
    private func refreshLibrary() {
        if kind == .series { vodStore.refreshSeries(servers: servers) } else { vodStore.refreshMovies(servers: servers) }
    }
    /// The hero page an episode row belongs to: its series.
    private func heroKey(_ p: WatchProgress) -> String? {
        kind == .series ? p.seriesID : p.vodID
    }
    /// Nested-push router for pushed details (identity-stable, see
    /// VODPushRouter).
    @State private var pushRouter = VODPushRouter()
    /// tvOS: like heroFocusRequest, but lands on the hero button that had
    /// focus last (Up from Play from Beginning returned to Resume, Logan
    /// 2026-09-04). Declared unguarded: the carousel binding is built in
    /// shared code.
    @State private var heroRestoreRequest = false
    /// tvOS grid: seven columns, 24 pt gutters (shelf width + rail math use it too).
    private let tvGridColumns = 7
    private let tvGridColumnSpacing: CGFloat = 24

    // Search / filter state. Declared unguarded: the search, provider and
    // people helpers are shared code even though only tvOS shows the
    // inline field (iOS build broke when these sat under #if os(tvOS)).
    @State private var showSearchField = false
    /// Dispatcharr Direct Connect: M3U account id -> name, for the provider
    /// filter on search results. Empty for other server types.
    @State private var providerNames: [Int: String] = [:]
    @State private var selectedProviderID: Int?
    /// Cast & crew search: the TMDB person the query resolved to and their
    /// films found in the library.
    @State private var personMatchName: String?
    @State private var personMatches: [VODDisplayItem] = []
    @State private var personSearchTask: Task<Void, Never>?
    /// Search circle focus: Menu collapses the field and lands here.
    @FocusState private var searchCircleFocused: Bool

    @State private var searchText = ""
    @State private var hiddenGroups: Set<String> = []
    @State private var showManageGroups = false
    #if os(iOS)
    /// GH #20 (Android parity): auto-hide the iPhone tab bar while the
    /// poster grid scrolls down; any upward scroll reveals it
    /// (TabBarScrollTracker). Phone-gated in the observer, so iPad
    /// keeps its bar.
    @State private var gridTabBarHidden = false
    @State private var tabBarTracker = TabBarScrollTracker()
    /// System search presented (the header's search icon opens it).
    #if os(iOS)
    @FocusState private var iosSearchFocused: Bool
    /// Bumped when the phone search opens; the library header's onChange
    /// scrolls itself to the top (the proxy lives at that call site).
    @State private var scrollToLibraryTick = 0
    #endif
    #endif
    @State private var navPath = NavigationPath()
    #if os(tvOS)
    @State private var showSortMenu = false
    @State private var showFilterMenu = false
    @State private var searchFieldFocused = false
    /// Focused poster id; the rail's Right returns to the last one that is
    /// still in the grid.
    @FocusState private var gridFocus: String?
    /// Set to move focus onto the hero's Resume (scroll-to-top landing).
    @State private var heroFocusRequest = false
    /// True while a hero button has focus: shows the fixed tab-bar guide.
    @State private var heroHasFocus = false
    /// Whether the Movies pill is currently on screen. The TabView slides
    /// the whole bar above the top edge once content scrolls; a focus
    /// guide whose target is off screen is ignored by the engine (trace
    /// 2026-09-04 14:06: pill at y -301, guide at y 0, Up did nothing).
    @State private var tabBarOnScreen = true
    #if os(tvOS)
    @FocusState private var topCatcherFocused: Bool
    #endif
    @State private var lastGridFocus: String?
    @State private var railFocusRequest: String?
    #endif
    /// Re-sorted library waiting until the user is back at the top: applying
    /// it mid-scroll reordered the grid under the focused poster.
    /// Result held while the grid must not rebuild, with the key it was
    /// computed for (a newer key drops it rather than applying stale order).
    @State private var pendingDerived: (key: LibraryKey, value: LibraryDerived)?
    /// The catalog `derived` was made from.
    @State private var listedCatalog: String?
    /// Rail top edge. Written only while the rail rides with the grid; once
    /// parked the value stops changing, so scrolling the grid costs no
    /// body re-evaluation. nil until the grid is first measured.
    @State private var railTop: CGFloat?
    /// Rail slides in while a grid poster or a rail letter has focus.
    #if os(tvOS)
    @State private var railVisible = false
    #else
    @State private var railVisible = false  // touch: only while the grid fills the display
    #endif
    @State private var railFocused = false
    @State private var railHideTask: Task<Void, Never>?
    /// Scroll geometry for the rail jump, kept OUT of view state so the
    /// per-frame writes never re-evaluate the body. Row pitch and the
    /// grid's content-space top let a click scroll to an absolute offset:
    /// ScrollViewReader.scrollTo(id) silently no-ops for lazy grid rows
    /// that have not been built yet (device log 2026-09-03).
    private final class ScrollGeometryBox {
        /// Phone rail visibility and park offset, observed ONLY by
        /// PhoneRailFade (never by this view): a @State flip on the tab at
        /// the pills crossing re-rendered the whole tab, ~25 ms (Instruments
        /// on DVR 2026-09-09; same structure here, TV Shows included).
        let phoneRail = DVRPhoneRailState()
        /// The ScrollView's position, held OUTSIDE @State: bound as @State
        /// it wrote view state on every scroll frame and re-rendered the
        /// whole tab (phone probe 2026-09-09: 102 of 128 layout passes over
        /// 12 ms during a bounce, plus a re-grab after it). Programmatic
        /// scrolls go through scrollContent(toY:), which bumps a tick so the
        /// ScrollView re-reads the binding once.
        var position = ScrollPosition()
        var contentOffsetY: CGFloat = 0
        var gridTopVisible: CGFloat = 0
        var rowPitch: CGFloat = 0
        var gridWidth: CGFloat = 0
    var watchlistShelfHeight: CGFloat = 0
    var viewportHeight: CGFloat = 0
    }
    @State private var geometryBox = ScrollGeometryBox()
    @State private var scrollPositionTick = 0
    private var scrollPositionBinding: Binding<ScrollPosition> {
        Binding(get: { geometryBox.position }, set: { geometryBox.position = $0 })
    }
    private func scrollContent(toY y: CGFloat) {
        geometryBox.position.scrollTo(y: y)
        scrollPositionTick += 1
    }
    #if os(tvOS)
    @FocusState private var railCatcherFocused: Bool
    #endif
    @State private var resumePlayingURL: IdentifiableURL?
    @State private var resumePlayingTitle = ""
    @State private var resumePlayingHeaders: [String: String] = [:]
    @State private var resumeVodID: String?
    @State private var resumePosterURL: String?
    @State private var resumeServerID: String?
    @State private var resumePositionMs: Int32 = 0
    /// Continue Watching version switching (ATV log 2026-08-17). Populated
    /// best-effort as the resume cover mounts so the in-player Switch Version
    /// list matches what the detail page offers for the same title.
    @State private var resumeVersionOptions: [VODVersionOption] = []
    @State private var resumeVersionSelectionKey: String = ""

    private var hiddenGroupsKey: String { kind == .series ? "hiddenSeriesGroups" : "hiddenMovieGroups" }
    /// Filter page, Providers tab: M3U account ids the user switched off.
    private var disabledProvidersKey: String { kind == .series ? "disabledSeriesProviders" : "disabledMovieProviders" }
    @State private var disabledProviders: Set<String> = []

    /// Groups the user hid PLUS every group that only lives on disabled
    /// providers. This is what the library, pills and shelves filter by.
    private var effectiveHiddenGroups: Set<String> {
        guard !disabledProviders.isEmpty else { return hiddenGroups }
        var out = hiddenGroups
        for cat in libraryCategories where !cat.providerIDs.isEmpty {
            if cat.providerIDs.allSatisfy({ disabledProviders.contains(String($0)) }) {
                out.insert(cat.name)
            }
        }
        return out
    }

    /// Groups offered on the Filter page's Groups tab: only those on an
    /// enabled provider (categories with no provider info always show).
    private var groupsForEnabledProviders: [String] {
        libraryCategories.filter { cat in
            cat.providerIDs.isEmpty || cat.providerIDs.contains { !disabledProviders.contains(String($0)) }
        }.map(\.name)
    }

    // Movies tab redesign (2026-09): hero + shelves + library grid.
    /// Unfinished watch progress, newest first; filtered to movies on the
    /// active playlist below. Same query ContinueWatchingSection runs, held
    /// here too so the hero can lead with the newest resume point.
    @Query(
        filter: #Predicate<WatchProgress> { !$0.isFinished },
        sort: \WatchProgress.updatedAt, order: .reverse
    ) private var allProgress: [WatchProgress]
    /// Watchlist, newest first; scoped to the active playlist below.
    @Query(sort: \WatchlistEntry.addedAt, order: .reverse)
    private var watchlistEntries: [WatchlistEntry]
    /// Every watch-progress row, finished ones included: Recommended for You
    /// seeds from what was WATCHED and never suggests it back.
    @Query(sort: \WatchProgress.updatedAt, order: .reverse)
    private var progressHistory: [WatchProgress]

    // Seasonal Collections (Movies only) and Recommended for You.
    /// The holiday filter across the whole library; nil = off.
    @State private var activeCollection: SeasonalCollection? = nil
    /// A studio (Movies) or network (TV Shows) from the request server filtering the library;
    /// a collection and a studio or network clear each other.
    @State private var activeBrand: Brand?
    /// The picked studio's or network's titles: the playlist's copies and cards to request.
    @State private var brandBuilt: (brand: Brand, items: [VODDisplayItem])?
    @State private var brandGridCache = SearchGridCache()
    @State private var showBrowseBy = false
    /// A collection build in flight, the catalog count it was built at, and a bump that asks for
    /// one more build once it is done.
    @State private var collectionBuilding = false
    @State private var collectionBuiltCount = -1
    @State private var collectionRebuild = 0
    /// For You or Library; nil with no media server, where the page has it all.
    @Environment(\.mediaSubTab) private var mediaSubTab
    /// The collection's ids in display order; nil while building.
    @State private var collectionList: VODWindowList? = nil
    /// TMDB movie ids tagged for the active collection; nil until fetched
    /// (empty = no key, or TMDB had nothing: title/group matching only).
    @State private var collectionIDs: Set<String>? = nil
    /// The collection those ids belong to.
    @State private var collectionIDsFor: SeasonalCollection? = nil
    /// The request server's titles for the collection: the playlist's copies it knows only by
    /// name, then up to 40 to request, as grid cards.
    @State private var collectionOthers: (collection: SeasonalCollection, items: [VODDisplayItem])?
    /// TMDB ids of the request server's titles for the collection that the playlist has by id:
    /// they join the build, so they sit in the library's part of it.
    @State private var collectionTagged: (collection: SeasonalCollection, ids: Set<String>)?
    /// The collection with the request server's titles in their sorted places; until it lands
    /// the library's part shows alone.
    @State private var collectionMerged: MediaGridList?
    /// A request card picked in the grid: its request page, or the media server's page.
    @State private var requestPage: SeerrTitle?
    /// The titles only Plex has (Android's server rows), as tiles for the library grid.
    @State private var plexCards: [VODDisplayItem] = []
    /// Bumps when Plex's library list changes.
    @State private var plexLibraryTick = 0
    /// The library with the Plex-only tiles in their sorted places; until it lands the
    /// playlist's part shows alone.
    @State private var libraryMerged: MediaGridList?
    /// Plex-only titles matching the query, for the search results.
    @State private var plexSearchCards: (query: String, items: [VODDisplayItem]) = ("", [])
    /// Whether For You has a Ready to Watch row and a My Requests row for this tab.
    @State private var requestRows: (ready: Bool, waiting: Bool) = (false, false)
    /// Search hits from the request server that neither the playlist nor the media server has,
    /// as grid cards, for the query they answer.
    @State private var searchCards: (query: String, items: [VODDisplayItem]) = ("", [])
    /// A query naming a studio or network: its titles, the playlist's copies and the ones to request.
    @State private var namedCards: (query: String, items: [VODDisplayItem]) = ("", [])
    /// The search grid with the cards sorted in, kept until its inputs change.
    private final class SearchGridCache { var key = ""; var items: [VODDisplayItem] = [] }
    @State private var searchGridCache = SearchGridCache()
    @State private var recommendedItems: [VODDisplayItem] = []
    /// The request server's picks after what was watched: the playlist's copy where it has one,
    /// else a card to request. Alternated with the library's own in one row.
    @State private var recommendedOthers: [VODDisplayItem] = []
    @AppStorage("moviesSortOrder") private var movieSortRaw = MoviesSortOrder.titleAZ.rawValue
    @AppStorage("seriesSortOrder") private var seriesSortRaw = MoviesSortOrder.titleAZ.rawValue
    private var sortOrderRaw: String {
        get { kind == .series ? seriesSortRaw : movieSortRaw }
        nonmutating set { if kind == .series { seriesSortRaw = newValue } else { movieSortRaw = newValue } }
    }
    /// Genre pill selection; nil = All. Not persisted: a filter that
    /// silently survives a relaunch reads as "my movies vanished".
    @State private var selectedGenre: String? = nil

    /// Hidden titles for this playlist (long-press Hide). Observed so the
    /// grid, shelves and pills update the moment a title is hidden.
    @ObservedObject private var hiddenTitles = HiddenVODStore.shared
    /// Pill label for the Hidden category. Sits first in the pill row,
    /// only while this playlist has at least one hidden title of this kind.
    static let hiddenPillLabel = "Hidden"
    private var hasHiddenTitles: Bool {
        hiddenTitles.hasHidden(type: kindString, serverID: activeServerIDString)
    }
    /// The Filter list's "Hidden" row, checked by the user. Unchecked by
    /// default, so the category pill appears only once they ask for it.
    private var hiddenCategoryOn: Bool {
        hiddenTitles.isCategoryVisible(type: kindString, serverID: activeServerIDString)
    }
    /// The pill exists only when the row is offered AND checked.
    private var hiddenPillAvailable: Bool { hasHiddenTitles && hiddenCategoryOn }
    /// True while the Hidden category is selected: every list shows only
    /// hidden titles, and the long-press offers Unhide.
    private var showingHiddenOnly: Bool {
        hiddenPillAvailable && selectedGenre == MoviesView.hiddenPillLabel
    }
    private var hiddenKeys: Set<String> {
        hiddenTitles.snapshot(serverID: activeServerIDString)
    }
    /// Library grid's top edge in scroll-view coordinates. The alphabet
    /// rail rides with it, then sticks once it reaches the top inset.
    /// Grid top edge reaches the rail through a layout preference (not
    /// @State): a state write per scroll frame re-evaluated this whole
    /// body, 5k grid rows included (Logan 2026-09-03: still not smooth).
    private struct GridTopKey: PreferenceKey {
        nonisolated(unsafe) static var defaultValue: CGFloat? = nil
        static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
            if let v = nextValue() { value = v }
        }
    }
    #if os(tvOS)
    /// tvOS: the tab bar hides once the library scrolls past the top so
    /// the grid gets the whole screen; it returns near the top.
    @State private var tvTabBarHidden = false
    @State private var wantsTabBarHidden = false
    /// True from a scroll-to-top request until the bar is back on screen.
    /// Rapid Up presses during the animation each restarted it (video +
    /// trace 2026-09-04 15:39), so while it is in flight the top strip is
    /// unmounted and further hero-focus scroll requests are ignored.
    @State private var scrollToTopInFlight = false
    @State private var barPollTask: Task<Void, Never>?
    /// Content offset past which the tab bar hides: top inset (60) + hero
    /// (420) + carousel catcher and spacing. Below it the hero is still on
    /// screen and Up from any hero button reaches the pill natively.
    /// The Continue Watching header (24 pt semibold) plus the shelf gap
    /// under it pushes the hero down by this much (Logan 2026-09-11).
    private var heroHeaderBlockHeight: CGFloat { 37 }
    private var heroHideThreshold: CGFloat {
        560 + (heroIsContinueWatching ? heroHeaderBlockHeight : 0)
    }
    /// Offsets beyond roughly one screen use the position scroll (an
    /// animated reader scroll crawled through every row from deep in the
    /// grid); shorter hops use the reader scroll, which animates in step
    /// with the focus engine.
    private var deepJumpThreshold: CGFloat {
        geometryBox.viewportHeight > 0 ? geometryBox.viewportHeight + 300 : 1400
    }
    #endif
    @State private var scrollIsIdle = true

    /// User-tunable UI scale (0.85-1.5). Text scales everywhere (VODDisplayScale); the grid only
    /// where the default 120 px minimum can feel cramped on wide displays;
    /// iPhone grids stay at their designed minimums (user scale is a no-op in
    /// the ternary below), and tvOS ignores the setting entirely.
    @AppStorage("uiScale") private var uiScale: Double = 1.0

    #if os(tvOS)
    private var columns: [GridItem] {
        // Seven columns, tiles flex to fill (Logan 2026-09-04).
        Array(repeating: GridItem(.flexible(), spacing: tvGridColumnSpacing), count: tvGridColumns)
    }
    private let gridRowSpacing: CGFloat = 48
    #else
    private var columns: [GridItem] {
        // On iPhone the phone-sized minimum is always used. On iPad / Mac the
        // user's uiScale slider stretches the minimum so posters read larger.
        let clamped = max(0.85, min(1.5, uiScale))
        let isRegular = UIDevice.current.userInterfaceIdiom != .phone
        // Phone: three across, like the mockup (Logan 2026-09-05).
        if !isRegular { return Array(repeating: GridItem(.flexible(), spacing: 8), count: 3) }
        let minimum: CGFloat = 120 * clamped
        let maximum: CGFloat = 160 * clamped
        return [GridItem(.adaptive(minimum: minimum, maximum: maximum), spacing: 12)]
    }
    private let gridRowSpacing: CGFloat = 16
    #endif

    /// Auth headers for the active Dispatcharr server, used by AuthPosterImage.
    /// Cached: `authHeaders` reads the Keychain (API key) and sysctl
    /// (default User-Agent) every call, and every poster cell asked for it
    /// on every layout pass (Time Profiler 2026-09-04: a third of main
    /// thread time during the scroll).
    @State private var dispatcharrHeaders: [String: String] = [:]

    private var dispatcharrHeadersKey: String {
        servers.map { "\($0.id)|\($0.isActive)|\($0.supportsVOD)|\($0.type)" }.joined(separator: ",")
    }

    private func refreshDispatcharrHeaders() {
        guard let s = servers.first(where: { $0.supportsVOD && $0.type == .dispatcharrAPI && $0.isActive })
                   ?? servers.first(where: { $0.supportsVOD && $0.type == .dispatcharrAPI })
        else { dispatcharrHeaders = [:]; return }
        dispatcharrHeaders = s.authHeaders
    }

    private var isSearching: Bool { !searchText.isEmpty }

    /// Where a card plays from, on every poster of every view, so a title reads the same wherever it shows.
    private func searchBadge(_ item: VODDisplayItem) -> String? {
        if RequestCards.isCard(item) { return RequestCards.title(of: item).map(RequestCards.note) }
        if PlexCards.isCard(item) { return SourceBadge.of(onPlex: true, inPlaylist: false) }
        return MediaServerManager.shared.downloadTag(item) ?? MediaServerManager.shared.libraryBadge(item)
    }

    /// Search hits before the provider filter (drives the provider pills).
    /// Title matches (local + server), plus local rows whose cast or
    /// director text contains the query, plus the TMDB person's films
    /// that exist in the library (personMatches). Sorted by the tab's
    /// sort order (Logan 2026-09-04).
    private var searchHits: [VODDisplayItem] { catalogSearchHits }

    /// Library hits for the current query, answered by a catalog query
    /// instead of a walk of an in-memory array (the array is gone, and on a
    /// 350k library the walk was the whole point of the change). Refreshed
    /// per keystroke, off the main actor, by `refreshSearchHits`.
    @State private var catalogSearchHits: [VODDisplayItem] = []
    @State private var searchHitsTask: Task<Void, Never>?

    /// Re-runs the library half of the search. Kept per keystroke by design
    /// (feedback: VOD search fires per keystroke BY DESIGN); the work is now
    /// one indexed LIKE on a background queue rather than a full scan.
    private func refreshSearchHits() {
        searchHitsTask?.cancel()
        let q = searchText
        guard !q.isEmpty else { catalogSearchHits = []; return }
        let hidden = hiddenKeys
        let onlyHidden = showingHiddenOnly
        let sort = sortOrder
        let extra = searchResults + personMatches
        let k = kind
        searchHitsTask = Task { @MainActor in
            var combined = await vodStore.searchCatalog(kind: k, query: q, hiddenTitleKeys: onlyHidden ? [] : hidden)
            guard !Task.isCancelled else { return }
            var ids = Set(combined.map { $0.id })
            for r in extra where ids.insert(r.id).inserted { combined.append(r) }
            combined = HiddenVODStore.apply(combined, hiddenKeys: hidden, onlyHidden: onlyHidden)
            catalogSearchHits = MoviesView.sortItems(combined, by: sort)
        }
    }

    private var filteredMovies: [VODDisplayItem] {
        if !searchText.isEmpty {
            // A provider pick re-runs the server search with the account
            // filter; local rows carry no provider, so only the server's
            // answer counts then.
            if selectedProviderID != nil {
                return MoviesView.sortItems(
                    HiddenVODStore.apply(searchResults, hiddenKeys: hiddenKeys, onlyHidden: showingHiddenOnly),
                    by: sortOrder)
            }
            return searchHits
        }
        // Not searching: the grid reads `libraryMovies`, the windowed
        // catalog list, and never this array.
        return []
    }

    /// Whether the navigation stack is at root (no detail pushed).
    var isAtRoot: Bool { navPath.isEmpty }

    /// Movies & TV Shows Display Scale (Android parity, Logan 2026-09-27):
    /// multiplies the app text scale for this page on every platform, the
    /// way Android's WithDisplayScale multiplies fontScale.
    var body: some View {
        vodPageContent.modifier(VODDisplayScale())
    }

    @ViewBuilder
    private var vodPageContent: some View {
        let _ = TabProbe.body("MoviesView")
        NavigationStack(path: $navPath) {
            ZStack {
                Color.appBackground.ignoresSafeArea()

                if libraryCount == 0 && (isLoadingLibrary || (!hasLoadedLibrary && libraryError == nil)) {
                    // Before the first sweep of this session has run (the
                    // series sweep starts after the movie one), this is
                    // "loading", not "No TV Shows" (Logan 2026-09-04).
                    LoadingView(message: "Loading \(kindLower)…")
                } else if let err = libraryError, libraryCount == 0 {
                    errorView(err)
                } else if libraryCount == 0 {
                    emptyState
                } else {
                    content
                }
            }
            .navigationDestination(for: VODDisplayItem.self) { item in
                VODDetailView(item: item, isPlaying: $isPlaying)
                    // Nested pushes (Related, Known For) append to THIS path.
                    // A detail's own navigationDestination(item:) pushing a
                    // value already in the path wedged the stack (Logan
                    // 2026-09-04 16:11/16:14: A -> Related B -> Related A hung).
                    .environment(\.vodPushHandler, pushRouter)
            }
            #if os(iOS)
            // No .navigationTitle on iOS, OnDemandView hosts the
            // Movies / Series pill selector above this view and the
            // pills serve as the section identifier. A title here
            // would duplicate the header.
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #if os(tvOS)
            // Assert the tab bar visible at the grid root so popping a pushed
            // VODDetailView (which hides it) restores it on tvOS 27. Hidden
            // while the library is scrolled down (Logan 2026-09-03: the grid
            // gets the whole screen); scrolling back near the top restores it.
            // Also hidden while a detail is pushed: the detail's own
            // .toolbar(.hidden) did not win over this root assertion on
            // tvOS 27 (bar stayed on the movie page, Logan 2026-09-04).
            .toolbar((tvTabBarHidden || !navPath.isEmpty) ? .hidden : .visible, for: .tabBar)
            #endif
            #if os(iOS)
            // Phone pass (Logan 2026-09-05): no navigation bar; the hero
            // starts under the status bar. Search is an inline pill field
            // under the library header, where the search circle is, like
            // Android (Logan 2026-09-09); the page scrolls the header to
            // the top so the results land in view.
            // iPhone Duo vertical bar: the bar stays on to carry the actions.
            .aerioPhoneNavigationBarHidden()
            #endif
            .task(id: activeCollection) {
                // TMDB's keyword-tagged movies for the collection. Its own
                // task so the library sweep's republish cannot cancel the walk.
                // Run again on the way back from a title, where the list on screen has to stay.
                if collectionIDsFor != activeCollection { collectionIDs = nil }
                collectionIDsFor = activeCollection
                guard let c = activeCollection, kind == .movie else { return }
                guard TMDBPosters.isEnabled, let key = TMDBPosters.apiKey else {
                    collectionIDs = []
                    return
                }
                let ids = await TMDBService.movieIDs(forKeywords: c.tmdbKeywords, apiKey: key)
                guard !Task.isCancelled else { return }
                collectionIDs = ids
            }
            .task(id: collectionWarmupKey) { await warmSeasonalCollection() }
            .task(id: collectionKey) {
                // The catalog count is not in the key: a build that restarted on every sweep
                // update never finished on a TV, and the collection spun forever. A build runs
                // to the end, then runs once more if the catalog grew meanwhile.
                guard let c = activeCollection, kind == .movie, let ids = collectionIDs else {
                    collectionList = nil
                    collectionBuilding = false
                    return
                }
                collectionBuilding = true
                let count = libraryCount
                let list = await vodStore.collectionLibrary(
                    kind: kind, collection: c, tmdbIDs: ids.isEmpty ? ids : ids.union(taggedIDs(for: c)),
                    hiddenGroups: effectiveHiddenGroups, hiddenTitleKeys: hiddenKeys,
                    sortRaw: sortOrderRaw)
                guard !Task.isCancelled else { return }
                collectionList = list
                collectionBuiltCount = count
                collectionBuilding = false
                if libraryCount != count { collectionRebuild += 1 }
            }
            .onChange(of: libraryCount) { _, count in
                if !collectionBuilding, collectionList != nil, collectionBuiltCount != count { collectionRebuild += 1 }
            }
            .task(id: collectionOthersKey) { await loadCollectionOthers() }
            .onReceive(MediaServerManager.shared.$plexMovies) { _ in if kind == .movie { plexLibraryTick += 1 } }
            .onReceive(MediaServerManager.shared.$plexShows) { _ in if kind == .series { plexLibraryTick += 1 } }
            .task(id: plexCardsKey) { await loadPlexCards() }
            .onReceive(MediaServerManager.shared.$openRequests) { all in
                let asks = MediaServerManager.shared.mayRequest
                let mine = all.filter { $0.title.isMovie == (kind == .movie) }
                let rows = (ready: asks && mine.contains { $0.state == .ready },
                            waiting: asks && mine.contains { $0.state != .ready })
                if rows != requestRows { requestRows = rows }
            }
            .task(id: libraryMergeKey) {
                // Like the collection's merge: the windowed list is read off the main thread.
                let list = derived.library
                let cards = plexCards
                guard libraryTakesPlexCards, !cards.isEmpty else {
                    libraryMerged = nil
                    return
                }
                let sort = sortOrderRaw
                let merged = await Task.detached(priority: .userInitiated) {
                    MediaGridList.merged(list, others: cards, sortRaw: sort)
                }.value
                guard !Task.isCancelled else { return }
                libraryMerged = merged
            }
            .task(id: "plex|\(searchText)|\(selectedProviderID ?? 0)|\(plexCards.count)") { loadPlexSearchCards() }
            .task(id: "\(searchText)|\(MediaServerManager.shared.mayRequest)") { await loadSearchCards() }
            .task(id: "named|\(searchText)|\(hiddenKeys.count)") { await loadNamedCards() }
            .task(id: collectionMergeKey) {
                // The merge reads the windowed list, each read a possible database query: off the
                // main thread. The collection shows without the request server's titles until then.
                guard let list = collectionList, let c = activeCollection,
                      let extras = collectionOthers, extras.collection == c, !extras.items.isEmpty else {
                    collectionMerged = nil
                    return
                }
                let sort = sortOrderRaw
                let items = extras.items
                let merged = await Task.detached(priority: .userInitiated) {
                    MediaGridList.merged(list, others: items, sortRaw: sort)
                }.value
                guard !Task.isCancelled else { return }
                collectionMerged = merged
            }
            .task(id: recommendedKey) {
                guard isSelected, libraryCount > 0 else { return }
                let watched = watchedIDs
                let listed = watchlistIDs
                let hidden = hiddenKeys
                let prefix = kindString + "|"
                let hiddenIDs = Set(hidden.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
                let items = await VODRecommendations.recommended(
                    store: vodStore, kind: kind, watchedIDs: watched,
                    watchlistIDs: listed, excludeIDs: hiddenIDs.union(inProgressIDs))
                guard !Task.isCancelled else { return }
                recommendedItems = items
            }
            .task(id: recommendedOthersKey) { await loadRecommendedOthers() }
            .task(id: libraryKey) {
                // The filter and the sort run in SQL and hand back row ids
                // plus rail buckets, never rows: about 9 bytes per title, so
                // a 350,000 title library costs a few MB here instead of the
                // gigabytes the mapped array needed.
                let hidden = effectiveHiddenGroups
                let genre = selectedGenre == MoviesView.hiddenPillLabel ? nil : selectedGenre
                let hiddenIDs = hiddenKeys
                let onlyHidden = showingHiddenOnly
                let catalog = vodStore.catalogKey
                let list = await vodStore.library(kind: kind, hiddenGroups: hidden,
                                                  hiddenTitleKeys: hiddenIDs, genre: genre,
                                                  onlyHidden: onlyHidden, sortRaw: sortOrderRaw)
                guard !Task.isCancelled else { return }
                let recent = await vodStore.recentlyAdded(kind: kind, hiddenGroups: hidden,
                                                          hiddenTitleKeys: hiddenIDs)
                guard !Task.isCancelled else { return }
                let result = LibraryDerived(library: list, recentlyAdded: recent)
                #if os(tvOS)
                // Held while the bar is hidden OR the scroll is moving: the
                // library sweep republishes every 5 s and each rebuild of a
                // multi-thousand-item grid mid-scroll read as stutter (Time
                // Profiler + log 2026-09-04 15:18, test ran during the sweep).
                let hold = tvTabBarHidden || !scrollIsIdle
                #else
                // Phone: same hold while the finger is down or the scroll is
                // decelerating (Logan 2026-09-06, "a lot of refreshing when I
                // scroll down"); applied as soon as the scroll rests.
                let hold = !scrollIsIdle
                #endif
                if hold && !derived.library.isEmpty {
                    pendingDerived = (libraryKey, result)
                } else {
                    derived = result
                    pendingDerived = nil
                    listedCatalog = catalog
                }
            }
            .onChange(of: hiddenPillAvailable) { _, has in
                // Unhiding the last title takes the pill away; drop the
                // selection with it so the grid is not left on a dead filter.
                if !has, selectedGenre == MoviesView.hiddenPillLabel { selectedGenre = nil }
            }
            .onAppear {
                pushRouter.push = { navPath.append($0) }
                refreshDispatcharrHeaders(); refreshHeroPages(); refreshWatchlistItems()
                enrichArt()
                reportScreenPresence()
            }
            // Screen presence for the sweep's foreground mode (Logan
            // 2026-09-16). Both VOD tabs stay MOUNTED in the TabView, so
            // appear / disappear alone is not enough: the tab has to be the
            // selected one AND the app has to be active.
            .onChange(of: isSelected) { _, _ in reportScreenPresence() }
            .onChange(of: scenePhase) { _, _ in reportScreenPresence() }
            .onDisappear { VODSweepActivity.shared.setOnScreen(kind, false) }
            .onChange(of: heroPagesKey) { _, _ in refreshHeroPages() }
            .onChange(of: hasLoadedLibrary) { _, loaded in if loaded { enrichArt() } }
            .onChange(of: TMDBArtCache.shared.version) { _, _ in heroPages = heroPages.map { applyBackdrop($0) } }
            .onChange(of: watchlistKey) { _, _ in refreshWatchlistItems() }
            .task { await MediaServerManager.shared.refreshWatchlists() }
            .onReceive(MediaServerManager.shared.$plexWatch) { _ in adoptPlexWatchlist() }
            .onReceive(MediaServerManager.shared.$serverWatch.dropFirst()) { _ in adoptPlexWatchlist() }
            .onChange(of: libraryCount) { _, _ in adoptPlexWatchlist() }
            .onChange(of: dispatcharrHeadersKey) { _, _ in refreshDispatcharrHeaders() }
            .onAppear {
                hiddenGroups = HiddenGroupsStore.load(forKey: hiddenGroupsKey)
                disabledProviders = HiddenGroupsStore.load(forKey: disabledProvidersKey)
                // v1.6.22: same guard as TVShowsView.onAppear. The
                // previous `movies.isEmpty && !isLoadingMovies`
                // check re-fired refreshMovies every time SwiftUI
                // rebuilt the view after a legitimately-empty load,
                // producing a refresh loop. Compare the active
                // server's id to `currentMoviesServerID` (set when
                // a load begins) so we tell "fresh server" from
                // "already tried this server, server has no
                // movies". Pull-to-refresh and the Try Again
                // button still bypass this guard.
                let activeServerID = (servers.first(where: { $0.isActive }) ?? servers.first)?.id
                let alreadyTriedThisServer = activeServerID != nil
                    && vodStore.currentMoviesServerID == activeServerID
                if libraryCount == 0
                    && !isLoadingLibrary
                    && !alreadyTriedThisServer {
                    refreshLibrary()
                }
            }
            .sheet(isPresented: $showManageGroups) {
                ManageGroupsSheet(
                    title: "Manage Groups",
                    allGroups: libraryCategories.map(\.name),
                    storageKey: hiddenGroupsKey,
                    onDismiss: { updated in
                        hiddenGroups = updated
                    },
                    hiddenCategoryAvailable: hasHiddenTitles,
                    hiddenCategoryOn: hiddenCategoryOn,
                    onToggleHiddenCategory: {
                        hiddenTitles.setCategoryVisible(!hiddenCategoryOn,
                                                        type: kindString,
                                                        serverID: activeServerIDString)
                    }
                )
            }
            .refreshable {
                refreshLibrary()
                // Allow the task one tick to start so isLoadingMovies flips to true first.
                try? await Task.sleep(for: .milliseconds(50))
                while isLoadingLibrary {
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            .onChange(of: searchText) { _, query in
                // Fire server-side search so items not yet locally fetched are found.
                if query.isEmpty { selectedProviderID = nil }
                if !query.isEmpty { activeCollection = nil; activeBrand = nil }
                searchLibrary(query, providerID: selectedProviderID)
                searchPeople(query)
                // Library half of the search: a catalog query per keystroke,
                // off the main actor.
                refreshSearchHits()
            }
            .onChange(of: searchResults.count) { _, _ in refreshSearchHits() }
            .onChange(of: personMatches.count) { _, _ in refreshSearchHits() }
            .onChange(of: sortOrderRaw) { _, _ in if isSearching { refreshSearchHits() } }
            .task(id: activeServerIDString) { await loadProviderNames() }
            // Browse and the seasonal pill pick outside this page: a collection filters the
            // library here, a title opens here.
            .onReceive(MediaBrowsePick.shared.$collection) { picked in
                guard let picked, kind == .movie, mediaSubTab != .forYou else { return }
                DispatchQueue.main.async {
                    MediaBrowsePick.shared.collection = nil
                    collectionList = nil
                    selectedGenre = nil
                    activeBrand = nil
                    activeCollection = picked
                    // The holiday in season is cleared from its lit chip in the views row instead.
                    if picked != inSeasonCollection { focusPickChip() }
                }
            }
            .onReceive(MediaBrowsePick.shared.$brand) { picked in
                guard let picked, picked.isStudio == (kind == .movie), mediaSubTab != .forYou else { return }
                DispatchQueue.main.async {
                    MediaBrowsePick.shared.brand = nil
                    pickBrand(picked)
                    focusPickChip()
                }
            }
            .task(id: brandTaskKey) {
                guard let b = activeBrand else { brandBuilt = nil; return }
                if brandBuilt?.brand != b { brandBuilt = nil }
                let items = await titlesOf(b)
                guard !Task.isCancelled else { return }
                brandBuilt = (b, items)
            }
            .onReceive(MediaBrowsePick.shared.$clearCollection) { clear in
                guard clear, kind == .movie, mediaSubTab != .forYou else { return }
                DispatchQueue.main.async {
                    MediaBrowsePick.shared.clearCollection = false
                    collectionList = nil
                    activeCollection = nil
                }
            }
            .onReceive(MediaBrowsePick.shared.$openItem) { item in
                guard let item, mediaSubTab != .forYou, item.type == kind else { return }
                DispatchQueue.main.async {
                    MediaBrowsePick.shared.openItem = nil
                    navPath.append(item)
                }
            }
            .sheet(item: $requestPage) { title in
                NavigationStack { SeerrTitleView(title: title, playlist: playlistLookup.closing { requestPage = nil }) }
            }
            .onChange(of: navPath) { _, path in
                isDetailPushed = !path.isEmpty
            }
            .modifier(ReportsLibraryCollection(active: activeCollection,
                                               enabled: kind == .movie && mediaSubTab == .library))
            .onChange(of: popRequested) { _, pop in
                if pop && !navPath.isEmpty {
                    navPath.removeLast()
                    popRequested = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .syncManagerDidApplyPreferences)) { _ in
                // Reload hidden groups from UserDefaults after an iCloud sync applies remote prefs.
                hiddenGroups = HiddenGroupsStore.load(forKey: hiddenGroupsKey)
                disabledProviders = HiddenGroupsStore.load(forKey: disabledProvidersKey)
            }
            #if os(tvOS)
            // Top Shelf deep link for a movie → navigate to its detail view.
            // Warm-launch path: app is already in memory, movies are loaded,
            // notification fires. Cold-launch path below (in onChange) catches
            // the case where movies arrive AFTER the deep link was received.
            .onReceive(NotificationCenter.default.publisher(for: .aerioOpenVOD)) { notif in
                guard let vodType = notif.userInfo?["vodType"] as? String, vodType == kindString,
                      let vodID = notif.userInfo?["vodID"] as? String else { return }
                tryHandleMovieDeepLink(id: vodID)
            }
            .onChange(of: libraryCount) { _, _ in
                // Cold-launch path: deep link stored launchVODID in UserDefaults,
                // and now the catalog just gained rows.
                guard UserDefaults.standard.string(forKey: "launchVODType") == kindString,
                      let pendingID = UserDefaults.standard.string(forKey: "launchVODID") else { return }
                tryHandleMovieDeepLink(id: pendingID)
            }
            #endif
            .fullScreenCover(item: $resumePlayingURL) { wrapper in
                PlayerView(
                    urls: [wrapper.url],
                    title: resumePlayingTitle,
                    headers: resumePlayingHeaders,
                    isLive: false,
                    artworkURL: resumePosterURL.flatMap { URL(string: $0) },
                    vodID: resumeVodID,
                    vodPosterURL: resumePosterURL,
                    vodServerID: resumeServerID,
                    vodType: progressType,
                    resumePositionMs: resumePositionMs,
                    vodVersionOptions: resumeVersionOptions,
                    vodSelectedVersionID: VODVersionSelectionStore
                        .selection(forKey: resumeVersionSelectionKey),
                    vodVersionSelectionKey: resumeVersionSelectionKey
                )
                .onDisappear { isPlaying = false }
            }
            .fullScreenCover(item: $plexPlaying) { PlexPlayerView(target: $0) }
            .onReceive(MediaServerManager.shared.$continueEntries) { entries in
                guard entries != plexContinue else { return }
                plexContinue = entries
            }
            // Leaving this tab, or entering the fullscreen player, cancels
            // and closes search (Logan 2026-09-16).
            .onDismissSearch {
                #if os(iOS)
                iosSearchFocused = false
                #endif
                guard showSearchField || !searchText.isEmpty else { return }
                showSearchField = false
                searchText = ""
                activeCollection = nil
                activeBrand = nil
                selectedProviderID = nil
                personMatchName = nil
                personMatches = []
            }
        }
    }

    #if os(tvOS)
    /// Looks up a movie by ID in the given list and pushes its detail view
    /// onto the nav stack. Clears any existing detail first so repeated
    /// deep links don't stack. Clears the UserDefaults deep-link markers
    /// on success so the cold-launch handler doesn't re-fire later.
    private func tryHandleMovieDeepLink(id: String) {
        Task { @MainActor in
            // A title only the media server has opens the same page, once its library is read.
            if ServerShowSource.key(id: id, serverID: ServerOnlyMarks.standInServerID) != nil {
                guard let item = ServerTitleItems.item(pageID: id, isMovie: kind == .movie) else { return }
                finishMovieDeepLink(item)
                return
            }
            guard let item = await vodStore.items(kind: kind, ids: [id])[id] else { return }
            finishMovieDeepLink(item)
        }
    }

    private func finishMovieDeepLink(_ item: VODDisplayItem) {
        UserDefaults.standard.removeObject(forKey: "launchVODID")
        UserDefaults.standard.removeObject(forKey: "launchVODType")
        UserDefaults.standard.removeObject(forKey: "launchOnMovies")
        UserDefaults.standard.removeObject(forKey: "launchOnSeries")
        debugLog("🔗 MoviesView: deep link → pushing \(item.name)")
        navPath = NavigationPath()
        navPath.append(item)
    }
    #endif

    /// `startAt`: override the saved position (Play from Beginning).
    /// Continue Watching resume: asks Play Here / Play on <receiver> while a
    /// remote session is active (PlayWhereRouter). Without a stored URL it
    /// opens the detail page, whose Play asks instead.
    private func resumeFromContinueWatching(_ progress: WatchProgress, startAt: Int32? = nil) {
        guard progress.streamURL.flatMap(URL.init(string:)) != nil else {
            resumePicked(progress, startAt: startAt)
            return
        }
        PlayWhereRouter.shared.request(title: progress.title, item: .nonLive) {
            resumePicked(progress, startAt: startAt)
        }
    }

    private func resumePicked(_ progress: WatchProgress, startAt: Int32? = nil) {
        // If we have a stored stream URL, launch playback directly with the saved position
        let resumeServer: ServerConnection? = progress.serverID
            .flatMap(UUID.init(uuidString:))
            .flatMap { uuid in servers.first(where: { $0.id == uuid }) }
        // A Continue Watching URL saved before the playlist moved is rebuilt on
        // the address in use, or played without the key; with Xtream Codes
        // credentials on an address the playlist left it is not used at all,
        // and the catalog title below plays instead (ServerConnection.keyedStream).
        let savedHeaders = resumeServer?.authHeaders ?? dispatcharrHeaders
        let gated: (url: URL, headers: [String: String])? = {
            guard let urlStr = progress.streamURL, let storedURL = URL(string: urlStr) else { return nil }
            guard let resumeServer else { return (storedURL, savedHeaders) }
            return resumeServer.keyedStream(storedURL, headers: savedHeaders)
        }()
        if let opened = gated {
            resumePlayingTitle = progress.title
            resumeVodID = progress.vodID
            resumePosterURL = progress.posterURL
            resumeServerID = progress.serverID
            resumePositionMs = startAt ?? progress.positionMs
            resumePlayingHeaders = opened.headers
            // Same title key the detail page and the player use. Resume
            // plays the version the page shows (owner 2026-11-17): the
            // stored URL carries whichever copy last played, so it is
            // pointed at the title's chosen version first. The position is
            // the title's, whatever copy it was saved from.
            resumeVersionSelectionKey = progress.serverID
                .flatMap(UUID.init(uuidString:))
                .map { uuid in
                    VODVersionSelectionStore.storageKey(serverID: uuid,
                                                        itemType: kindString,
                                                        itemID: progress.vodID)
                } ?? ""
            var url = opened.url
            // Movies only: an episode row's vodID is the episode's, not the
            // series key the series page pins under (TVShowsView owns that).
            if kind == .movie,
               let followed = VODVersionSelectionStore.urlFollowingSelection(url, key: resumeVersionSelectionKey) {
                debugLog("[VOD-VERSION] resume \(progress.vodID): stored URL pointed at the title's version (selection \(VODVersionSelectionStore.selection(forKey: resumeVersionSelectionKey).map(String.init) ?? "auto"))")
                url = followed
            }
            // ATV log 2026-08-17 (Logan): this fast path mounted the player
            // cover directly, skipping the teardown VODDetailView does before
            // its own cover. A minimized live channel therefore kept decoding
            // UNDER the movie - two mpv instances, both audible - until the
            // user stopped the live stream by hand. Same call, same reason as
            // the v1.6.23 fix in VODDetailView.startPlayback.
            PlayerSession.shared.exit()
            // Same log, second symptom: Continue Watching passed no version
            // options, so Switch Version was empty in the player even for a
            // title that shows several copies when opened from Movies. Load
            // them for this resume so the two entry points behave alike; the
            // fetch is best-effort and never gates playback starting.
            resumeVersionOptions = []
            loadResumeVersionOptions(progress: progress, resumeURL: url, server: resumeServer)
            // TEST (AVPlayer VOD): unified container first; false = engine
            // off or non-VOD shape, legacy cover mounts unchanged.
            if PlayerSession.shared.beginVOD(
                title: progress.title,
                streamURL: url,
                headers: resumePlayingHeaders,
                posterURL: progress.posterURL.flatMap { URL(string: $0) },
                vodID: progress.vodID,
                serverID: progress.serverID,
                vodType: progressType,
                resumePositionMs: startAt ?? progress.positionMs,
                versionSelectionKey: resumeVersionSelectionKey.isEmpty ? nil : resumeVersionSelectionKey,
                episodeInfo: progressType == "episode"
                    ? .fromProgress(title: progress.title,
                                    seasonNumber: progress.seasonNumber,
                                    episodeNumber: progress.episodeNumber)
                    : nil) {
                isPlaying = true
                return
            }
            resumePlayingURL = IdentifiableURL(url: url)
            isPlaying = true
            return
        }
        // No stored URL (a progress row synced from another device, or one
        // saved before the URL was kept): movies resolve the catalog title
        // and play it at the saved position, as Android's media hero does
        // (Resume goes straight to the player). Only a title with no
        // playable URL, and series, still open the details.
        if let key = heroKey(progress) {
            let k = kind
            let startMs = startAt ?? progress.positionMs
            Task { @MainActor in
                guard let item = await vodStore.items(kind: k, ids: [key])[key] else { return }
                if k == .movie {
                    debugLog("[VOD-RESUME] continue watching row has no URL, playing catalog title id=\(key) at \(startMs)ms")
                    playMovie(item, resumePositionMs: startMs)
                } else {
                    navPath.append(item)
                }
            }
        }
    }

    /// Fetch this title's provider copies so the resume player can offer
    /// Switch Version. Mirrors VODDetailView.loadVersionProviders +
    /// buildVersionOptions for the movie case; failures are silent (older
    /// Dispatcharr builds lack /provider-info/, and a missing list just
    /// means the player shows no version row, exactly as before).
    private func loadResumeVersionOptions(progress: WatchProgress,
                                          resumeURL: URL,
                                          server: ServerConnection?) {
        // Movie copies only; episode versions are picked on the series page.
        guard kind == .movie else { return }
        // Fall back to the active Dispatcharr server: a watch-progress row
        // synced from another device can carry a serverID this install does
        // not have, and the resume itself already falls back the same way.
        let resolved = server ?? servers.first(where: {
            $0.isActive && $0.type == .dispatcharrAPI
        }) ?? servers.first(where: { $0.type == .dispatcharrAPI })
        guard let resolved, resolved.type == .dispatcharrAPI,
              let numericID = Int(progress.vodID) else {
            debugLog("[VOD-VERSION] resume skipped: no dispatcharr server or non-numeric id \(progress.vodID)")
            return
        }
        // Take the movie's Dispatcharr UUID straight out of the resume URL
        // (/proxy/vod/movie/<uuid>[/<session>]) rather than looking the title
        // up in libraryItems. The first attempt did the catalog lookup and
        // silently found nothing on device (ATV retest 2026-08-17) - the row
        // may not be loaded yet during the 2.5-minute VOD sync, and a synced
        // progress row can name a title this device never fetched. The URL is
        // always present because it is what we are about to play.
        let uuid = VODVersionOption.proxyUUID(in: resumeURL, kind: "movie") ?? ""
        guard !uuid.isEmpty else {
            debugLog("[VOD-VERSION] resume skipped: no uuid in \(resumeURL.path)")
            return
        }
        let server = resolved
        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                 auth: .apiKey(server.effectiveApiKey),
                                 userAgent: server.effectiveUserAgent,
                                 authMode: server.dispatcharrHeaderMode)
        Task { @MainActor in
            guard let providers = try? await api.getMovieProviders(movieID: numericID) else {
                debugLog("[VOD-VERSION] resume \(progress.vodID): providers fetch failed")
                return
            }
            guard providers.count > 1 else {
                debugLog("[VOD-VERSION] resume \(progress.vodID): \(providers.count) copy, no picker")
                return
            }
            // Same label pipeline as the detail page's picker (Logan
            // 2026-08-26: the in-player rows must show the same measured
            // quality info): account + container, then measured
            // descriptors, then the AVPlayer support note. Learn-cache
            // fills in immediately; server measurements land in a second
            // context push below.
            var learned: [Int: VODLearnedStream] = [:]
            for rel in providers {
                if let l = VODVersionMeasurementStore.lookup(optionID: rel.id) {
                    learned[rel.id] = l
                }
            }
            var media: [Int: DispatcharrVODProviderMedia] = [:]
            // Local funcs are nonisolated by default even inside a
            // @MainActor Task closure; annotate or the store call fails
            // to compile under strict concurrency.
            @MainActor func pushOptions() {
                let labels = VODVersionLabeler.labels(providers: providers,
                                                      media: media, learned: learned)
                resumeVersionOptions = VODVersionOption.movieOptions(
                    providers: providers, movieUUID: uuid, api: api,
                    label: { labels[$0.id] ?? $0.displayLabel })
                // Container path (beginVOD): the options resolved AFTER the
                // launch; hand them to the session so Switch Version works
                // there too. No-op when the legacy cover is playing.
                MultiviewStore.shared.updateVODVersionContext(
                    vodID: progress.vodID,
                    options: resumeVersionOptions,
                    selectedID: VODVersionSelectionStore.selection(forKey: resumeVersionSelectionKey),
                    selectionKey: resumeVersionSelectionKey.isEmpty ? nil : resumeVersionSelectionKey)
            }
            pushOptions()
            debugLog("[VOD-VERSION] resume \(progress.vodID): \(resumeVersionOptions.count) provider copies")
            // Measured stream properties, capped at 3 concurrent fetches
            // (mirrors VODDetailView.loadVersionMedia): a copy the server
            // has not inspected yet costs an upstream round trip.
            let relationIDs = providers.map(\.id)
            await withTaskGroup(of: (Int, DispatcharrVODProviderMedia?).self) { group in
                var next = 0
                func addTask() {
                    guard next < relationIDs.count else { return }
                    let relationID = relationIDs[next]
                    next += 1
                    group.addTask {
                        (relationID, try? await api.getMovieProviderMedia(movieID: numericID,
                                                                          relationID: relationID))
                    }
                }
                for _ in 0..<min(3, relationIDs.count) { addTask() }
                for await (relationID, m) in group {
                    if let m, m.hasAnyMeasurement { media[relationID] = m }
                    addTask()
                }
            }
            if !media.isEmpty { pushOptions() }
        }
    }

    // MARK: - Derived data (redesign)

    private var sortOrder: MoviesSortOrder {
        MoviesSortOrder(rawValue: sortOrderRaw) ?? .titleAZ
    }

    private var activeServerIDString: String? {
        (servers.first(where: { $0.isActive }) ?? servers.first)?.id.uuidString
    }

    /// Movie progress rows scoped to the active playlist (rows with no
    /// serverID predate per-server progress and stay visible everywhere).
    private var movieProgress: [WatchProgress] {
        let rows = allProgress.filter { p in
            guard p.vodType == progressType else { return false }
            guard let sid = activeServerIDString else { return true }
            return p.serverID == nil || p.serverID == sid
        }
        guard kind == .series else { return rows }
        // One hero page per series: the newest episode row wins.
        var seen = Set<String>()
        return rows.filter { p in
            guard let sid = p.seriesID else { return false }
            return seen.insert(sid).inserted
        }
    }

    /// Newest resume point, if any. The hero leads with it.
    private var heroProgress: WatchProgress? { movieProgress.first }

    /// Library minus hidden groups, before genre and sort.

    // Perf (Logan 2026-09-03: 4 fps scrolling the grid): these used to be
    // computed properties, so every body evaluation (every focus move and
    // every scroll frame that updates gridTopY) re-sorted all ~5k titles
    // with a localized compare, several times over. They are now computed
    // once per input change, off the main thread, into `derived`.
    struct LibraryDerived: Equatable {
        /// The grid's list: a windowed view of the catalog, not an array of
        /// titles. Only the row ids and rail buckets are resident.
        var library: VODWindowList = .empty
        var recentlyAdded: [VODDisplayItem] = []
        /// Rail letters present in the library, straight off the window list.
        var railLetters: Set<String> { library.railLetters }
        /// First grid row anchor per rail letter. Index based, so a rail jump
        /// never reads a row to know where to go.
        var firstGridID: [String: String] { library.firstAnchorByLetter }

        static func == (lhs: LibraryDerived, rhs: LibraryDerived) -> Bool {
            lhs.library === rhs.library && lhs.recentlyAdded.map(\.id) == rhs.recentlyAdded.map(\.id)
        }
    }
    @State private var derived = LibraryDerived()

    private struct LibraryKey: Hashable {
        let revision: Int
        let count: Int
        let catalogKey: String?
        let hidden: Set<String>
        let genre: String?
        let sort: String
        let hiddenIDs: Set<String>
        let onlyHidden: Bool
    }
    private var libraryKey: LibraryKey {
        LibraryKey(revision: vodStore.catalogRevision,
                   count: libraryCount,
                   catalogKey: vodStore.catalogKey,
                   hidden: effectiveHiddenGroups, genre: selectedGenre, sort: sortOrderRaw,
                   hiddenIDs: hiddenKeys, onlyHidden: showingHiddenOnly)
    }

    /// The library sort, also applied to search results (Logan 2026-09-04).
    /// The library grid itself is sorted in SQL; this stays for the search
    /// result array, which is bounded.
    nonisolated static func sortItems(_ items: [VODDisplayItem], by sort: MoviesSortOrder) -> [VODDisplayItem] {
        var library = items
        let keys = Dictionary(uniqueKeysWithValues: library.map {
            ($0.id, String(AlphabetRail.stripQualityPrefix($0.name))
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))
        })
        func byTitle(_ a: VODDisplayItem, _ b: VODDisplayItem) -> Bool {
            let ka = keys[a.id] ?? "", kb = keys[b.id] ?? ""
            if ka != kb { return ka < kb }
            return a.id < b.id
        }
        func ratingValue(_ i: VODDisplayItem) -> Double { Double(i.rating) ?? 0 }
        switch sort {
        case .titleAZ:    library.sort(by: byTitle)
        case .titleZA:    library.sort { byTitle($1, $0) }
        case .yearNewest:
            library.sort {
                if $0.releaseYear != $1.releaseYear { return $0.releaseYear > $1.releaseYear }
                return byTitle($0, $1)
            }
        case .yearOldest:
            // Unknown years sink to the end rather than leading the list.
            library.sort {
                let a = $0.releaseYear.isEmpty ? "9999" : $0.releaseYear
                let b = $1.releaseYear.isEmpty ? "9999" : $1.releaseYear
                if a != b { return a < b }
                return byTitle($0, $1)
            }
        case .ratingHigh:
            library.sort {
                let a = ratingValue($0), b = ratingValue($1)
                if a != b { return a > b }
                return byTitle($0, $1)
            }
        case .recentlyAdded:
            library.sort {
                let a = $0.addedAt ?? .distantPast
                let b = $1.addedAt ?? .distantPast
                if a != b { return a > b }
                return byTitle($0, $1)
            }
        }
        return library
    }

    /// Up to 20 newest titles by source add time (cached).
    private var recentlyAdded: [VODDisplayItem] { derived.recentlyAdded }

    /// Hero pages: every Continue Watching title (newest first, up to 12).
    /// Empty when nothing is resumable: the hero section is Continue
    /// Watching and nothing else (Logan 2026-09-14).
    /// Cached hero pages. The old computed form ran a linear search over
    /// the whole library for each resume row on EVERY body pass, and a
    /// tvOS focus move re-evaluates the body (Time Profiler 2026-09-04
    /// 15:24: a third of main thread time while stepping rows).
    @State private var heroPages: [MoviesHeroPage] = []
    /// TMDB landscape art per hero item id, for rows without a backdrop
    /// (a portrait poster cropped to the hero frame read as badly scaled,
    /// Logan 2026-09-04).
    @State private var heroBackdrops: [String: URL] = [:]

    /// True when the hero carries at least one WatchProgress row. With the
    /// library fallback page gone this is true whenever a hero exists.
    private var heroIsContinueWatching: Bool {
        heroPages.contains { $0.hasProgress }
    }

    private var heroPagesKey: String {
        let progress = movieProgress.prefix(12).map { "\($0.vodID)|\($0.positionMs)" }.joined(separator: ",")
        let plex = plexContinue.map { "\($0.item.ratingKey)|\($0.item.viewOffsetMs)|\($0.item.lastViewedAt)" }.joined(separator: ",")
        return "\(progress)#\(plex)#\(libraryCount)#\(recentlyAdded.first?.id ?? "")#\(effectiveHiddenGroups.count)#\(hiddenKeys.count)#\(showingHiddenOnly)#\(isLoadingLibrary)"
    }

    @State private var heroPagesTask: Task<Void, Never>?

    /// The Plex server's partly watched titles (On Deck), for this tab's Continue Watching.
    @State private var plexContinue: [PlexContinueEntry] = []
    /// A Plex title started from Continue Watching.
    @State private var plexPlaying: PlexPlayTarget?

    private func refreshHeroPages() {
        heroPagesTask?.cancel()
        let progress = Array(movieProgress.prefix(12))
        let wanted = Array(Set(progress.compactMap(heroKey)))
        let k = kind
        let plexHere = plexContinue.filter { k == .series ? $0.isShow : !$0.isShow }
        let lookup = playlistLookup
        heroPagesTask = Task { @MainActor in
            // One indexed read for the dozen resume rows, instead of a linear
            // walk of the whole library on every body pass.
            let byID = wanted.isEmpty ? [:] : await vodStore.items(kind: k, ids: wanted)
            guard !Task.isCancelled else { return }
            // Each Plex title's playlist copy, so a title both have shows once, as the playlist's.
            var copies: [String: VODDisplayItem] = [:]
            for entry in plexHere {
                if let copy = await lookup.copy(of: plexTitle(of: entry)) { copies[entry.id] = copy }
                guard !Task.isCancelled else { return }
            }
            applyHeroPages(progress: progress, byID: byID,
                           plex: plexHere.map { (entry: $0, copy: copies[$0.id]) })
        }
    }

    /// The server's own title for an entry: the movie, or the show an episode belongs to.
    private func plexTitle(of entry: PlexContinueEntry) -> ServerItem {
        guard entry.isShow else { return entry.item }
        let key = entry.item.showKey ?? entry.item.ratingKey
        return MediaServerManager.shared.library.find(key, isMovie: false)
            ?? ServerItem(ratingKey: key, type: .show, title: entry.title, year: nil, thumb: entry.thumb,
                          summary: nil, partKey: nil, season: nil, episode: nil)
    }

    /// A stand-in for a title only Plex has, so it can sit with the playlist's pages.
    private func plexStandIn(_ entry: PlexContinueEntry) -> VODDisplayItem {
        let title = plexTitle(of: entry)
        let poster = MediaServerManager.shared.plexPoster(entry.thumb, width: 600)
        let year = title.year.map(String.init) ?? ""
        let id = "plex:" + entry.id
        if entry.isShow {
            return VODDisplayItem(series: VODSeries(
                id: id, name: title.title, posterURL: poster, backdropURL: nil,
                rating: "", plot: title.summary ?? "", genre: "", releaseDate: year,
                cast: "", director: "", categoryID: "", categoryName: "",
                serverID: MoviesHeroPage.plexStandIn, seasons: [], episodeCount: 0))
        }
        return VODDisplayItem(movie: VODMovie(
            id: id, name: title.title, posterURL: poster, backdropURL: nil,
            rating: "", plot: title.summary ?? "", genre: "", releaseDate: year, duration: "",
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: nil, containerExtension: "", serverID: MoviesHeroPage.plexStandIn))
    }

    private func applyHeroPages(progress: [WatchProgress], byID: [String: VODDisplayItem],
                                plex: [(entry: PlexContinueEntry, copy: VODDisplayItem?)] = []) {
        let local: [MoviesHeroPage] = progress.compactMap { p in
            guard let key = heroKey(p) else { return nil }
            // Series rows have no synthetic fallback: the episode row does
            // not carry the show's name or art.
            let item = byID[key] ?? (kind == .movie ? MoviesView.syntheticItem(from: p) : nil)
            // A hidden title stays out of Continue Watching too.
            guard let item, !hiddenTitles.isHidden(item) else { return nil }
            return MoviesHeroPage(item: item, progress: p)
        }
        // Plex's partly watched titles join (Android ServerContinue.choose): a title this app
        // already lists keeps this app's progress unless it was watched elsewhere since, one also
        // in the playlist shows as the playlist's title, and one only Plex has is a stand-in that
        // plays through Plex. A show is one page, its newest episode.
        var pages = local
        var watchedAt = local.map { Int64(($0.progress?.updatedAt.timeIntervalSince1970 ?? 0) * 1000) }
        var listed = Dictionary(local.enumerated().map { ($1.item.id, $0) }) { first, _ in first }
        let inStep = MediaPlaylistWatch.shared.enabled
        for (entry, copy) in plex {
            // The next episode may never have been played itself; its show was.
            let seenSec = max(entry.item.lastViewedAt, entry.isShow ? plexTitle(of: entry).lastViewedAt : 0)
            let page: MoviesHeroPage
            if let copy {
                guard !hiddenTitles.isHidden(copy) else { continue }
                if let at = listed[copy.id] {
                    guard let p = pages[at].progress else { continue }
                    let here = ServerContinue.Here(watchedAtMs: watchedAt[at], season: p.seasonNumber, episode: p.episodeNumber)
                    if inStep, ServerContinue.replaces(entry, lastViewedSec: seenSec, here: here) {
                        pages[at] = MoviesHeroPage(item: copy, progress: nil, plex: entry, olderHere: p)
                        watchedAt[at] = seenSec * 1000
                    } else {
                        pages[at].onServer = entry
                    }
                    continue
                }
                page = MoviesHeroPage(item: copy, progress: nil, plex: entry)
            } else {
                let item = plexStandIn(entry)
                guard listed[item.id] == nil else { continue }
                page = MoviesHeroPage(item: item, progress: nil, plex: entry,
                                      artHeaders: MediaServerManager.shared.serverImageHeaders(item.posterURL))
            }
            listed[page.item.id] = pages.count
            pages.append(page)
            watchedAt.append(seenSec * 1000)
        }
        // Whatever was watched last comes first, here or on a server.
        let newestFirst = pages.indices.sorted { (watchedAt[$0], $1) > (watchedAt[$1], $0) }
        let resumes = newestFirst.prefix(12).map { pages[$0] }
        if !resumes.isEmpty {
            heroPages = resumes.map { applyBackdrop($0) }
            fetchHeroBackdrops(for: resumes)
            return
        }
        // Progress rows exist but their titles are not loaded yet (the
        // sweep is still running): keep what is showing rather than
        // clearing the hero mid-sweep (Logan 2026-09-04: "carousel
        // replaced by a static single card" on TV Shows).
        if !progress.isEmpty, isLoadingLibrary { return }
        // The hero section exists ONLY for Continue Watching (Logan
        // 2026-09-14). With nothing resumable there is no hero at all: no
        // "Recently added" / "Featured" fallback card and no reserved
        // space, the page starts with the first shelf.
        heroPages = []
    }

    private func applyBackdrop(_ page: MoviesHeroPage) -> MoviesHeroPage {
        // A stand-in's art is Plex's, fetched with Plex's headers: no TMDB art goes with them.
        guard !page.plexOnly else { return page }
        var p = page
        p.backdropOverride = TMDBArtCache.shared.backdropURL(for: page.item) ?? heroBackdrops[page.item.id]
        return p
    }

    /// Fills heroBackdrops from TMDB for every hero page (TMDB is the
    /// priority when a key is set; the provider's art is the fallback);
    /// re-applies to the pages once fetched.
    private func fetchHeroBackdrops(for pages: [MoviesHeroPage]) {
        guard TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else { return }
        let missing = pages.filter { !$0.plexOnly && heroBackdrops[$0.item.id] == nil
            && TMDBArtCache.shared.backdropURL(for: $0.item) == nil }
        guard !missing.isEmpty else { return }
        Task { @MainActor in
            for page in missing {
                if let url = await TMDBService.backdropURL(for: page.item, apiKey: apiKey) {
                    heroBackdrops[page.item.id] = url
                }
            }
            heroPages = heroPages.map { applyBackdrop($0) }
        }
    }

    /// Genre pills: the visible categories, in store order, "All" first.
    private var genrePills: [String] {
        let hidden = effectiveHiddenGroups
        var pills = libraryCategories.map(\.name).filter { !hidden.contains($0) }
        // "Hidden" leads the Filter row, and only exists while something is
        // hidden. It is an ordinary pill: one press selects, another clears.
        if hiddenPillAvailable {
            pills.removeAll { $0 == MoviesView.hiddenPillLabel }
            pills.insert(MoviesView.hiddenPillLabel, at: 0)
        }
        return pills
    }

    /// Re-runs the warm-up when what a build depends on moves, or a collection is picked or cleared.
    private var collectionWarmupKey: String {
        "\(activeCollection == nil)|\(libraryCount > 0)|\(sortOrderRaw)|\(hiddenKeys.count)|\(effectiveHiddenGroups.count)"
    }

    /// Builds the holiday in season in the background so its chip or tile opens at once (a cold
    /// build took about 6 s on a TV with 133,000 movies; the store keeps the result until the
    /// catalog changes). Any screen may be showing, but never alongside playback: it waits while
    /// something plays and stops within half a second when playback starts, then tries again.
    private func warmSeasonalCollection() async {
        guard kind == .movie, activeCollection == nil, libraryCount > 0 else { return }
        let month = Calendar.current.component(.month, from: Date())
        guard let season = SeasonalCollection.ordered(month: month).first(where: { $0.months.contains(month) }) else { return }
        try? await Task.sleep(for: CollectionWarmup.startDelay)
        let store = vodStore
        let hidden = effectiveHiddenGroups
        let keys = hiddenKeys
        let sort = sortOrderRaw
        while !Task.isCancelled {
            while !CollectionWarmup.mayBuild(playing: MediaServerManager.playbackActive) {
                try? await Task.sleep(for: CollectionWarmup.waitInterval)
                if Task.isCancelled { return }
            }
            let ids: Set<String>
            if TMDBPosters.isEnabled, let key = TMDBPosters.apiKey {
                ids = await TMDBService.movieIDs(forKeywords: season.tmdbKeywords, apiKey: key)
            } else {
                ids = []
            }
            let finished = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    _ = await store.collectionLibrary(kind: .movie, collection: season, tmdbIDs: ids,
                                                      hiddenGroups: hidden, hiddenTitleKeys: keys, sortRaw: sort)
                    return !Task.isCancelled
                }
                group.addTask {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: CollectionWarmup.pollInterval)
                        if await MainActor.run(body: { MediaServerManager.playbackActive }) { return false }
                    }
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if finished {
                debugLog("[VOD-CAT] warmed \(season.rawValue)")
                return
            }
            debugLog("[VOD-CAT] warm-up of \(season.rawValue) paused: playback started")
        }
    }

    private var plexCardsKey: String {
        "\(plexLibraryTick)|\(vodStore.catalogRevision)|\(vodStore.catalogKey ?? "")|\(mediaSubTab != nil)|\(MediaServerManager.shared.serverConnected)"
    }

    /// The Plex-only tiles join the library's own order only unfiltered: they carry no genre and
    /// are never hidden. Not before the playlist's own list is there: alone they filled the grid
    /// with only the server's titles, which the playlist's then replaced on screen.
    private var libraryTakesPlexCards: Bool {
        ServerTiles.join(filtered: selectedGenre != nil || showingHiddenOnly, listed: listedCatalog, catalog: vodStore.catalogKey)
    }

    private var libraryMergeKey: String {
        "\(ObjectIdentifier(derived.library))|\(plexCards.count)|\(plexCards.first?.id ?? "")|\(sortOrderRaw)|\(libraryTakesPlexCards)"
    }

    /// The titles Plex has and the playlist does not (Android `serverOnly`), one tile each. Only
    /// beside a playlist with views up: with no playlist, the Plex library is the page itself.
    /// Until its catalog is known every title would look like one only the server has.
    private func loadPlexCards() async {
        let m = MediaServerManager.shared
        guard ServerTiles.wanted(serverConnected: m.serverConnected, hasViews: mediaSubTab != nil, catalog: vodStore.catalogKey) else {
            if !plexCards.isEmpty { plexCards = [] }
            return
        }
        let movies = kind == .movie
        let only = await playlistLookup.serverOnly(m.plexTitles(movies: movies), movies: movies)
        guard !Task.isCancelled else { return }
        let cards = PlexCards.cards(only)
        if cards.map(\.id) != plexCards.map(\.id) { plexCards = cards }
    }

    /// The Plex-only tiles whose title holds every word of the query; none for a provider pick,
    /// which only the playlist answers.
    private func loadPlexSearchCards() {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, selectedProviderID == nil, !plexCards.isEmpty else {
            if !plexSearchCards.items.isEmpty { plexSearchCards = ("", []) }
            return
        }
        let words = LibraryTitle.clean(q).split(separator: " ").map(String.init)
        let hits = plexCards.filter { card in
            let name = LibraryTitle.clean(card.name)
            return words.allSatisfy { name.contains($0) }
        }
        plexSearchCards = (searchText, hits)
    }

    /// The request server's titles for `c` that the playlist has by id.
    private func taggedIDs(for c: SeasonalCollection) -> Set<String> {
        collectionTagged?.collection == c ? collectionTagged?.ids ?? [] : []
    }

    private var collectionOthersKey: String {
        "\(activeCollection?.rawValue ?? "")|\(MediaServerManager.shared.mayRequest)|\(hiddenKeys.count)"
    }

    private var collectionMergeKey: String {
        let list = collectionList.map { String(describing: ObjectIdentifier($0)) } ?? "-"
        let extras = collectionOthers.map { "\($0.collection.rawValue)#\($0.items.count)" } ?? "-"
        return "\(list)|\(extras)|\(sortOrderRaw)"
    }

    /// The holiday's titles the request server has, mixed into the collection's order rather than
    /// after it: copies the playlist has by id join the build, copies it has only by name are
    /// added, and up to 40 of the rest (ranked across the holiday's keywords) can be requested.
    private func loadCollectionOthers() async {
        let m = MediaServerManager.shared
        guard let c = activeCollection, kind == .movie, m.mayRequest else {
            collectionOthers = nil
            collectionTagged = nil
            return
        }
        if collectionOthers?.collection != c { collectionOthers = nil }
        let lists = await m.tagged(keywords: c.tmdbKeywords)
        guard !Task.isCancelled else { return }
        let all = lists.flatMap { $0 }
        let byID = await vodStore.itemsByTMDBID(kind: .movie, tmdbIDs: all.map { String($0.tmdbId) })
        let copies = await playlistLookup.copies(of: all, movies: true)
        guard !Task.isCancelled else { return }
        let others = Suggestions.rank(lists, owned: Set(copies.keys), max: 40)
        var seen = Set<String>()
        let byName = copies.filter { byID[String($0.key)] == nil }.map(\.value)
            .filter { seen.insert($0.id).inserted && !hiddenTitles.isHidden($0) }
        collectionTagged = (c, Set(copies.keys.filter { byID[String($0)] != nil }.map(String.init)))
        collectionOthers = (c, byName + RequestCards.cards(others))
    }

    private var collectionKey: String {
        "\(activeCollection?.rawValue ?? "")|\(collectionIDs.map { String($0.count) } ?? "-")"
            + "|\(activeCollection.map { taggedIDs(for: $0).count } ?? 0)"
            + "|\(sortOrderRaw)|\(hiddenKeys.count)|\(effectiveHiddenGroups.count)|\(collectionRebuild)"
    }

    /// Ids (this tab's kind) the user has watched, newest first. A series is
    /// its show id, not an episode's.
    private var watchedIDs: [String] {
        let sid = activeServerIDString
        var seen = Set<String>()
        var out: [String] = []
        for p in progressHistory where p.vodType == progressType {
            if let sid, let ps = p.serverID, ps != sid { continue }
            let id = kind == .series ? p.seriesID : p.vodID
            guard let id, !id.isEmpty, seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    /// Started but unfinished titles: not suggested either (they are in
    /// Continue Watching).
    private var inProgressIDs: Set<String> {
        Set(movieProgress.compactMap { kind == .series ? $0.seriesID : $0.vodID })
    }

    private var watchlistIDs: [String] {
        let sid = activeServerIDString
        return watchlistEntries.filter { e in
            guard e.vodType == kindString else { return false }
            guard let sid else { return true }
            return e.serverID == nil || e.serverID == sid
        }.map(\.vodID)
    }

    /// One Recommended for You row: the library's picks and the request server's in turn, so
    /// both show from the start of the row.
    private var recommendedRow: [VODDisplayItem] {
        var seen = Set<String>()
        return Suggestions.alternate(recommendedItems, recommendedOthers).filter { seen.insert($0.id).inserted }
    }

    private var recommendedOthersKey: String {
        "\(isSelected)|\(mediaSubTab != nil)|\(MediaServerManager.shared.mayRequest)|\(libraryCount > 0)"
            + "|\(watchedIDs.prefix(8).joined(separator: ","))|\(watchlistIDs.prefix(8).joined(separator: ","))"
            + "|\(hiddenKeys.count)|\(MediaServerManager.shared.profileSwitches)"
    }

    /// Up to 20 of the request server's recommendations after the last eight titles watched (or,
    /// with none, the watchlist), ranked across them. Only with the views (a media or request
    /// server) and while the tab is on screen.
    private func loadRecommendedOthers() async {
        let m = MediaServerManager.shared
        guard isSelected, mediaSubTab != nil, m.mayRequest, libraryCount > 0 else {
            if !recommendedOthers.isEmpty { recommendedOthers = [] }
            return
        }
        let movies = kind == .movie
        let seedIDs = Array((watchedIDs.isEmpty ? watchlistIDs : watchedIDs).prefix(8))
        let rows = seedIDs.isEmpty ? [:] : await vodStore.items(kind: kind, ids: seedIDs)
        let seeds = seedIDs.compactMap { rows[$0] }.compactMap { Int(($0.movie?.tmdbID ?? $0.series?.tmdbID) ?? "") }
        var ranked: [SeerrTitle]
        if seeds.isEmpty {
            // No playlist title to start from: what the media server's watched titles lead to.
            ranked = await m.suggestions(movies: movies)
        } else {
            ranked = Suggestions.rank(await m.recommendations(seeds: seeds, movies: movies), owned: [], max: 20)
        }
        guard !Task.isCancelled else { return }
        ranked = Array(ranked.prefix(20))
        let copies = await playlistLookup.copies(of: ranked, movies: movies)
        guard !Task.isCancelled else { return }
        let skip = Set(watchedIDs + watchlistIDs)
        var seen = Set<String>()
        recommendedOthers = ranked.compactMap { title -> VODDisplayItem? in
            // A pick the playlist has shows as that copy; the rest can be requested.
            guard let copy = copies[title.tmdbId] else { return RequestCards.card(title) }
            return skip.contains(copy.id) || hiddenTitles.isHidden(copy) ? nil : copy
        }.filter { seen.insert($0.id).inserted }
    }

    /// Re-runs Recommended only when its inputs change (not on every sweep
    /// publish: each run can be a dozen TMDB requests).
    private var recommendedKey: String {
        "\(kind == .series ? "s" : "m")|\(activeServerIDString ?? "")|\(libraryCount > 0)"
            + "|\(TMDBPosters.isEnabled)|\(watchedIDs.prefix(8).joined(separator: ","))"
            + "|\(watchlistIDs.joined(separator: ","))|\(inProgressIDs.count)|\(hiddenKeys.count)"
    }

    /// The Collections row: one pill per holiday, in-season ones first.
    private var collectionsRow: some View {
        VStack(alignment: .leading, spacing: shelfTitleSpacing) {
            Text("Collections")
                .scaledFont(.headlineSmall)
                .foregroundColor(.textPrimary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: pillSpacing) {
                    ForEach(SeasonalCollection.ordered()) { c in
                        genrePill("\(c.emoji) \(c.label)", isSelected: activeCollection == c) {
                            toggleCollection(c)
                        }
                    }
                }
                .padding(.horizontal, 16)
                #if os(tvOS)
                .padding(.vertical, 12)
                #endif
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    private func toggleCollection(_ c: SeasonalCollection) {
        collectionList = nil
        selectedGenre = nil
        activeBrand = nil
        activeCollection = (activeCollection == c) ? nil : c
    }

    #if os(tvOS)
    /// The pick's chip at the head of the library, where the remote goes after a pick.
    @FocusState private var pickChipFocused: Bool
    #endif

    /// TV: any pick puts the remote on its chip at the head of the library, trying for about a
    /// second while the library and the chip come up.
    private func focusPickChip() {
        #if os(tvOS)
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if pickChipFocused { return }
                pickChipFocused = true
            }
        }
        #endif
    }

    /// A studio or network narrows the library; it clears a picked collection.
    private func pickBrand(_ b: Brand) {
        collectionList = nil
        activeCollection = nil
        selectedGenre = nil
        activeBrand = b
    }

    /// Clears the picked collection, studio or network.
    private func clearPick() {
        collectionList = nil
        activeCollection = nil
        activeBrand = nil
    }

    private var brandTaskKey: String {
        activeBrand.map { "\($0.isStudio)|\($0.id)|\($0.label)|\(hiddenKeys.count)" } ?? "-"
    }

    /// A studio or network is filtering the grid (not searching).
    private var brandActive: Bool { activeBrand != nil && !isSearching }

    /// The picked studio's or network's titles in the chosen order, one list whether a title is
    /// here or has to be requested; nil while they are being read.
    private var brandItems: [VODDisplayItem]? {
        guard let b = activeBrand, let built = brandBuilt, built.brand == b else { return nil }
        let key = "\(b.id)|\(built.items.count)|\(built.items.first?.id ?? "")|\(sortOrderRaw)"
        if brandGridCache.key == key { return brandGridCache.items }
        let items = RequestCards.sorted(built.items, sortRaw: sortOrderRaw)
        brandGridCache.key = key
        brandGridCache.items = items
        return items
    }

    /// The picked collection's or studio's name, for its chip and the empty line.
    private var pickLabel: String? {
        if collectionActive, let c = activeCollection { return c.label }
        if brandActive, let b = activeBrand { return b.label }
        return nil
    }

    /// Whether the picked collection's or studio's titles are still being read.
    private var pickLoading: Bool {
        if collectionActive { return collectionList == nil }
        if brandActive { return brandItems == nil }
        return false
    }

    /// "Christmas  48  ×": the picked collection, studio or network, cleared with one press. Just
    /// the name until the titles are counted. None for the holiday in season: its lit chip in the
    /// views row clears it, and the header already shows its name and count.
    @ViewBuilder private var collectionChip: some View {
        if headerShowsPickChip {
            pickChipLead.padding(.horizontal, 16)
        }
    }

    /// Android's header lead: a picked collection, studio or network shows as its chip in place
    /// of the library's title and count.
    private var headerShowsPickChip: Bool {
        showsCollectionChip && pickLabel != nil && !(collectionActive && activeCollection == inSeasonCollection)
    }

    @ViewBuilder private var pickChipLead: some View {
        if let label = pickLabel {
            let count: Int? = pickLoading ? nil : gridList.count
            BrowsePickChip(label: label, count: count) { clearPick() }
                #if os(tvOS)
                .focused($pickChipFocused)
                #endif
        }
    }

    /// Under the pills while a collection, studio or network is active: reading, or empty.
    @ViewBuilder private var collectionStatusView: some View {
        // Android: a spinner while the titles are read, then the empty line, centered where the
        // grid would be.
        if let label = pickLabel, pickLoading || gridList.isEmpty {
            Group {
                if pickLoading {
                    ProgressView().tint(.accentPrimary)
                } else {
                    Text("No \(label) titles found")
                        .scaledFont(.labelMedium.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                }
            }
        }
    }

    private var showsRecommended: Bool {
        !recommendedRow.isEmpty && !isSearching && !collectionActive && !brandActive && mediaSubTab != .library
    }
    /// The Collections row only where there are no views (no media or request server); with them,
    /// collections live in Browse and a pick shows as a chip in the library.
    private var showsCollections: Bool { kind == .movie && !isSearching && mediaSubTab == nil }
    /// The picked collection's chip and its status, in the library.
    private var showsCollectionChip: Bool { (collectionActive || brandActive) && mediaSubTab != nil }
    /// The holiday the views row offers as its shortcut (PlexTabHost.seasonal), which lights while
    /// it filters Library; only on the Library view, where that chip can clear it.
    private var inSeasonCollection: SeasonalCollection? {
        guard kind == .movie, mediaSubTab == .library else { return nil }
        let month = Calendar.current.component(.month, from: Date())
        return SeasonalCollection.ordered(month: month).first { $0.months.contains(month) }
    }
    /// Browse by, beside Sort and Manage Groups: holiday collections (Movies) and the request
    /// server's studios or networks.
    private var canBrowseBy: Bool {
        // Android: only beside the views, which is where collections moved out of the page.
        mediaSubTab != nil && (kind == .movie || MediaServerManager.shared.mayRequest)
    }

    /// The picks, grouped in a menu; a plain list in the tvOS dialog, which shows buttons only.
    @ViewBuilder private func browseByChoices(grouped: Bool) -> some View {
        // TV Shows lists its networks first.
        if grouped {
            if kind == .movie { Section(BrowseCopy.collections) { collectionChoices } }
            if MediaServerManager.shared.mayRequest { Section(BrowseCopy.brandsTitle(movies: kind == .movie)) { brandChoices } }
        } else {
            if kind == .movie { collectionChoices }
            if MediaServerManager.shared.mayRequest { brandChoices }
        }
        if activeCollection != nil || activeBrand != nil {
            Button(BrowseCopy.clear, role: .destructive) { clearPick() }
        }
    }

    @ViewBuilder private var collectionChoices: some View {
        ForEach(SeasonalCollection.ordered()) { c in
            Button(activeCollection == c ? "\(c.emoji) \(c.label)  \u{2713}" : "\(c.emoji) \(c.label)") {
                collectionList = nil
                selectedGenre = nil
                activeBrand = nil
                activeCollection = c
                focusPickChip()
            }
        }
    }

    @ViewBuilder private var brandChoices: some View {
        ForEach(Brand.of(movies: kind == .movie)) { b in
            Button(activeBrand == b ? "\(b.label)  \u{2713}" : b.label) {
                pickBrand(b)
                focusPickChip()
            }
        }
    }

    /// A search or a chosen collection needs the grid, whichever view is up.
    private var showsLibrary: Bool { mediaSubTab != .forYou || collectionActive || brandActive || isSearching }
    private var showsDecks: Bool { mediaSubTab != .library }
    /// TV For You puts the Watchlist under the media and request server rows.
    private var watchlistAfterServerRows: Bool {
        #if os(tvOS)
        return showsServerRows
        #else
        return false
        #endif
    }
    private var showsServerRows: Bool { mediaSubTab == .forYou && !collectionActive && !brandActive && !isSearching }
    private var mediaKind: PlexKind { kind == .series ? .shows : .movies }
    private var playlistLookup: PlaylistLookup { PlaylistLookup(store: vodStore, open: { navPath.append($0) }) }

    /// The library grid: visible movies, genre-filtered, sorted (cached).
    private var libraryMovies: VODWindowList {
        collectionActive ? (collectionList ?? .empty) : derived.library
    }

    /// What the grid shows: search results, a collection with the request server's titles in
    /// their places, or the library.
    private var gridList: MediaGridList {
        if isSearching { return MediaGridList(searchItems) }
        if collectionActive {
            let list = collectionList ?? .empty
            if let merged = collectionMerged, merged.base === list { return merged }
            return MediaGridList(list)
        }
        if brandActive { return MediaGridList(brandItems ?? []) }
        if libraryTakesPlexCards, !plexCards.isEmpty, let merged = libraryMerged, merged.base === derived.library {
            return merged
        }
        return MediaGridList(derived.library)
    }

    /// The search results with what the request server offers, one list in the chosen order,
    /// whether a title is already here or has to be requested. A provider pick or the Hidden
    /// category leaves the request server's titles out: they belong to neither.
    private var searchItems: [VODDisplayItem] {
        let base = filteredMovies
        guard selectedProviderID == nil, !showingHiddenOnly else { return base }
        let q = searchText
        let cards = searchCards.query == q ? searchCards.items : []
        let named = namedCards.query == q ? namedCards.items : []
        let plex = plexSearchCards.query == q ? plexSearchCards.items : []
        guard !cards.isEmpty || !named.isEmpty || !plex.isEmpty else { return base }
        let key = "\(q)|\(base.count)|\(base.first?.id ?? "")|\(base.last?.id ?? "")|\(cards.count)|\(named.count)|\(plex.count)|\(sortOrderRaw)"
        if searchGridCache.key == key { return searchGridCache.items }
        var seen = Set<String>()
        let all = base + plex + RequestCards.extras(owned: base + plex, found: cards) + named
        let items = RequestCards.sorted(all.filter { seen.insert($0.id).inserted }, sortRaw: sortOrderRaw)
        searchGridCache.key = key
        searchGridCache.items = items
        return items
    }

    /// The request server's hits for the query, after a pause in typing.
    private func loadSearchCards() async {
        let m = MediaServerManager.shared
        let query = searchText
        let q = query.trimmingCharacters(in: .whitespaces)
        guard m.mayRequest, q.count >= 2 else {
            if !searchCards.items.isEmpty { searchCards = ("", []) }
            return
        }
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        let movies = kind == .movie
        let found = await m.search(q).filter { $0.isMovie == movies }
        guard !Task.isCancelled else { return }
        let mine = await playlistLookup.copies(of: found, movies: movies)
        guard !Task.isCancelled else { return }
        let wanted = found.filter { mine[$0.tmdbId] == nil && m.plexItem(tmdbId: $0.tmdbId, isMovie: movies) == nil }
        searchCards = (query, RequestCards.cards(wanted))
    }

    /// A search naming a studio or network brings in its titles too: a built-in one, or for
    /// Movies any studio the request server knows by that name.
    private func loadNamedCards() async {
        let query = searchText
        guard MediaServerManager.shared.mayRequest,
              query.trimmingCharacters(in: .whitespaces).count >= 3 else { return }
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled,
              let brand = await MediaServerManager.shared.brandNamed(query, movies: kind == .movie) else { return }
        let items = await titlesOf(brand)
        guard !Task.isCancelled else { return }
        namedCards = (query, items)
    }

    /// A studio's or network's titles: the playlist's copies, then cards for the ones to request.
    private func titlesOf(_ brand: Brand) async -> [VODDisplayItem] {
        let titles = await MediaServerManager.shared.titles(of: brand)
        let copies = await playlistLookup.copies(of: titles, movies: brand.isStudio)
        var seen = Set<String>()
        let mine = titles.compactMap { copies[$0.tmdbId] }
            .filter { seen.insert($0.id).inserted && !hiddenTitles.isHidden($0) }
        return mine + RequestCards.cards(titles.filter { copies[$0.tmdbId] == nil })
    }

    /// The header's count: what the grid holds, but for a search only the titles found here, not
    /// the request server's cards beside them.
    private func headerCount(_ grid: MediaGridList) -> Int {
        guard isSearching else { return grid.count }
        return grid.reduce(0) { $0 + (RequestCards.isCard($1) ? 0 : 1) }
    }

    /// A request card opens its request page, or the media server's page when it is there.
    private func openCard(_ item: VODDisplayItem) {
        guard let title = RequestCards.title(of: item) else { return }
        if let hit = MediaServerManager.shared.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) {
            navPath.append(ServerTitleItems.item(hit))
        } else {
            requestPage = title
        }
    }

    /// A grid poster: a playlist title or a media server tile opens its title page (the same page
    /// for both), a request card its request page.
    @ViewBuilder private func gridPoster(_ item: VODDisplayItem, width: CGFloat? = nil) -> some View {
        if PlexCards.isCard(item) {
            NavigationLink(value: item) {
                // The media server's art, with its own headers: never the playlist server's.
                VODPosterCard(item: item, headers: MediaServerManager.shared.serverImageHeaders(item.posterURL), badge: searchBadge(item))
                    .frame(width: width)
            }
        } else if RequestCards.isCard(item) {
            Button { openCard(item) } label: {
                VODPosterCard(item: item, headers: dispatcharrHeaders, badge: searchBadge(item))
                    .frame(width: width)
            }
        } else {
            NavigationLink(value: item) {
                VODPosterCard(item: item, headers: dispatcharrHeaders, badge: searchBadge(item))
                    .frame(width: width)
            }
        }
    }

    /// The long-press menu of a grid poster.
    @ViewBuilder private func gridMenu(_ item: VODDisplayItem) -> some View {
        if PlexCards.isCard(item) {
            Button { navPath.append(item) } label: { Label("Details", systemImage: "info.circle") }
        } else if RequestCards.isCard(item) {
            Button { openCard(item) } label: { Label("Details", systemImage: "info.circle") }
        } else {
            watchlistMenuButton(item)
        }
    }

    /// A holiday collection is filtering the grid (Movies tab, not searching).
    private var collectionActive: Bool {
        kind == .movie && activeCollection != nil && !isSearching
    }

    /// "All Movies", or the active collection's name.
    private var libraryTitle: String {
        if collectionActive, let c = activeCollection { return "\(c.emoji) \(c.label)" }
        if brandActive, let b = activeBrand { return b.label }
        return "All \(kindTitle)"
    }

    private func cycleSort() {
        let all = MoviesSortOrder.allCases
        let idx = all.firstIndex(of: sortOrder) ?? 0
        sortOrderRaw = all[(idx + 1) % all.count].rawValue
    }

    /// Minimal item for a resume row whose catalog entry is not loaded
    /// (same shape ContinueWatchingSection synthesizes for View Movie).
    /// Watchlist rows for the active playlist, resolved against the loaded
    /// library (so the card carries the full movie) with a synthetic
    /// fallback so a saved title still shows before the sweep reaches it.
    /// Cached: as a computed property it walked all ~5k rows on every body
    /// pass of the focus scroll (Time Profiler 2026-09-04 18:50, ~80 ms per
    /// Up from the shelf to the hero).
    @State private var watchlistItems: [VODDisplayItem] = []

    private var watchlistKey: String {
        let rows = watchlistEntries.map { "\($0.vodID)|\($0.serverID ?? "")" }.joined(separator: ",")
        return "\(rows)#\(activeServerIDString ?? "")#\(libraryCount)"
    }

    @State private var watchlistTask: Task<Void, Never>?

    /// Titles on the Plex watchlist that this library holds join the Watchlist.
    private func adoptPlexWatchlist() {
        let k = kind
        let store = vodStore
        Task { @MainActor in
            await MediaServerManager.shared.adoptPlexWatchlist(kind: k) { ids in
                await store.itemsByTMDBID(kind: k, tmdbIDs: ids)
            }
        }
    }

    private func refreshWatchlistItems() {
        watchlistTask?.cancel()
        let sid = activeServerIDString
        let rows = watchlistEntries.filter { e in
            guard e.vodType == kindString else { return false }
            guard let sid else { return true }
            // A title only the media server has, saved from its page, is listed with the playlist's.
            return e.serverID == nil || e.serverID == sid || Self.isServerTitle(e)
        }
        guard !rows.isEmpty else { watchlistItems = []; return }
        let wanted = Array(Set(rows.map(\.vodID)))
        let hidden = hiddenKeys
        let k = kind
        watchlistTask = Task { @MainActor in
            // Indexed read for the saved ids, not a walk of the catalog.
            let byID = await vodStore.items(kind: k, ids: wanted)
            guard !Task.isCancelled else { return }
            watchlistItems = HiddenVODStore.apply(
                rows.compactMap { e in byID[e.vodID] ?? MoviesView.syntheticItem(from: e) },
                hiddenKeys: hidden, onlyHidden: false)
        }
    }

    /// A watchlist row saved from a server-only title's page (ServerShowSource).
    private static func isServerTitle(_ e: WatchlistEntry) -> Bool {
        e.serverID.flatMap { ServerShowSource.key(id: e.vodID, serverID: $0) } != nil
    }

    private static func syntheticItem(from e: WatchlistEntry) -> VODDisplayItem? {
        guard let sid = e.serverID, let serverUUID = UUID(uuidString: sid) else { return nil }
        if e.vodType == "series" {
            let show = VODSeries(
                id: e.vodID, name: e.title,
                posterURL: e.posterURL.flatMap { URL(string: $0) }, backdropURL: nil,
                rating: e.rating, plot: "", genre: "", releaseDate: e.releaseYear,
                cast: "", director: "", categoryID: "", categoryName: "",
                serverID: serverUUID, seasons: [], episodeCount: 0)
            return VODDisplayItem(series: show)
        }
        let movie = VODMovie(
            id: e.vodID, name: e.title,
            posterURL: e.posterURL.flatMap { URL(string: $0) }, backdropURL: nil,
            rating: e.rating, plot: "", genre: "", releaseDate: e.releaseYear, duration: "",
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: nil, containerExtension: "", serverID: serverUUID)
        return VODDisplayItem(movie: movie)
    }

    /// Long-press menu on a poster: Details, then Add to / Remove from
    /// Watchlist.
    @ViewBuilder
    private func watchlistMenuButton(_ item: VODDisplayItem) -> some View {
        let saved = watchlistEntries.contains { $0.vodID == item.id
            && ($0.serverID == nil || $0.serverID == item.serverID.uuidString) }
        Button {
            navPath.append(item)
        } label: {
            Label("Details", systemImage: "info.circle")
        }
        Button {
            WatchlistManager.toggle(item)
        } label: {
            Label(saved ? "Remove from Watchlist" : "Add to Watchlist",
                  systemImage: saved ? "bookmark.slash" : "bookmark")
        }
        HiddenVODStore.menuButton(item)
    }

    private static func syntheticItem(from p: WatchProgress) -> VODDisplayItem? {
        guard let sid = p.serverID, let serverUUID = UUID(uuidString: sid) else { return nil }
        let movie = VODMovie(
            id: p.vodID, name: p.title,
            posterURL: p.posterURL.flatMap { URL(string: $0) }, backdropURL: nil,
            rating: "", plot: "", genre: "", releaseDate: "", duration: "",
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: p.streamURL.flatMap { URL(string: $0) },
            containerExtension: "", serverID: serverUUID)
        return VODDisplayItem(movie: movie)
    }

    // MARK: - Hero playback

    /// Hero primary action: resume when there is progress, else play.
    private func heroPrimary(_ page: MoviesHeroPage) {
        let item = page.item
        if page.progress == nil, let entry = page.plex {
            if page.playsOnPlex {
                plexPlaying = PlexPlayTarget(item: entry.item, startMs: entry.item.viewOffsetMs)
            } else {
                // The playlist's copy, from wherever was watched last.
                MediaPlaylistWatch.shared.noteMovie(vodID: item.id, on: entry.item.ratingKey)
                let here = WatchProgressManager.getResumePosition(vodID: item.id, serverID: item.serverID.uuidString)
                playMovie(item, resumePositionMs: here ?? Int32(clamping: entry.item.viewOffsetMs))
            }
            return
        }
        if let p = page.progress {
            resumeFromContinueWatching(p, startAt: serverPlace(page))
        } else {
            playMovie(item, resumePositionMs: WatchProgressManager.getResumePosition(
                vodID: item.id, serverID: item.serverID.uuidString) ?? 0)
        }
    }

    /// Where a server left the same movie or episode, when that was later than this app did.
    private func serverPlace(_ page: MoviesHeroPage) -> Int32? {
        guard MediaPlaylistWatch.shared.enabled, let p = page.progress, let there = page.onServer?.item,
              there.type == .movie || (there.season == p.seasonNumber && there.episode == p.episodeNumber),
              p.durationMs == 0 || WatchRules.sameLength(playingMs: Int64(p.durationMs), serverMs: there.durationMs),
              let at = WatchRules.serverResume(
                serverOffsetMs: there.viewOffsetMs, serverSeenSec: there.lastViewedAt,
                localUpdatedMs: Int64(p.updatedAt.timeIntervalSince1970 * 1000) + ServerContinue.newerByMs)
        else { return nil }
        return Int32(clamping: at)
    }

    /// "Play from Beginning" on a Continue Watching page: starts at 0 and keeps the row.
    private func heroFromStart(_ page: MoviesHeroPage) {
        if page.progress == nil, let entry = page.plex, page.playsOnPlex {
            plexPlaying = PlexPlayTarget(item: entry.item, startMs: 0, fromStart: true)
        } else if kind == .series, let p = page.progress {
            resumeFromContinueWatching(p, startAt: 0)
        } else {
            playMovie(page.item, resumePositionMs: 0)
        }
    }

    /// Details: the title's page, the same one for a title only the media server has.
    private func heroDetails(_ page: MoviesHeroPage) {
        if page.plexOnly, let entry = page.plex {
            navPath.append(ServerTitleItems.item(plexTitle(of: entry)))
        } else {
            navPath.append(page.item)
        }
    }

    /// "Remove from Continue Watching": this app's row, and Plex's entry on this device.
    private func heroRemove(_ page: MoviesHeroPage) {
        // Both sides hold a title that is on both; either one left would bring it back.
        if let p = page.progress ?? page.olderHere {
            WatchProgressManager.delete(vodID: p.vodID, serverID: p.serverID)
        }
        if let entry = page.plex ?? page.onServer {
            MediaServerManager.shared.hideFromContinue(entry)
        }
    }

    /// Direct play, the same steps VODDetailView.startPlayback takes for a
    /// movie: resolve the Dispatcharr session URL, drop the API key when
    /// the session lives off-host, tear down live playback, then the
    /// unified container first and the legacy cover as fallback.
    private func playMovie(_ item: VODDisplayItem, resumePositionMs startAt: Int32) {
        guard item.movie?.streamURL != nil else {
            navPath.append(item)
            return
        }
        PlayWhereRouter.shared.request(title: item.name, item: .nonLive) {
            playMoviePicked(item, resumePositionMs: startAt)
        }
    }

    private func playMoviePicked(_ item: VODDisplayItem, resumePositionMs startAt: Int32) {
        guard let movie = item.movie, let catalogURL = movie.streamURL else { return }
        let server = servers.first(where: { $0.id == item.serverID })
        var headers = server?.authHeaders ?? [:]
        let key = VODVersionSelectionStore.storageKey(serverID: item.serverID,
                                                      itemType: "movie", itemID: item.id)
        // The title's chosen version, as the detail page's Play uses it.
        let url = VODVersionSelectionStore.urlFollowingSelection(catalogURL, key: key) ?? catalogURL
        Task { @MainActor in
            var resolved = url
            // A VOD URL saved before the playlist moved is rebuilt on the
            // address in use, or played without the key, or not at all with
            // Xtream Codes credentials in it (ServerConnection.keyedStream).
            if let server {
                guard let gated = server.keyedStream(url, headers: headers) else {
                    debugLog("[STALE-ADDRESS] movie play refused: its URL is on an address this playlist no longer uses")
                    return
                }
                resolved = gated.url
                headers = gated.headers
            }
            if let server, server.type == .dispatcharrAPI {
                let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                         auth: .apiKey(server.effectiveApiKey),
                                         userAgent: server.effectiveUserAgent,
                                         authMode: server.dispatcharrHeaderMode)
                let start = resolved
                resolved = (try? await api.resolveFinalURLForPlayback(start, ownAddresses: server.ownAddresses)) ?? start
                // Off the server's own addresses (host and port) or from
                // https to http: no key.
                if !api.playbackKeepsSignIn(from: start, to: resolved, ownAddresses: server.ownAddresses) {
                    headers = headers.filter {
                        $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame
                    }
                }
            }
            PlayerSession.shared.exit()
            if PlayerSession.shared.beginVOD(
                title: item.displayName,
                streamURL: resolved,
                headers: headers,
                posterURL: item.posterURL,
                vodID: item.id,
                serverID: item.serverID.uuidString,
                vodType: "movie",
                resumePositionMs: startAt,
                versionSelectionKey: key) {
                isPlaying = true
                return
            }
            resumePlayingTitle = item.name
            resumeVodID = item.id
            resumePosterURL = item.posterURL?.absoluteString
            resumeServerID = item.serverID.uuidString
            resumePositionMs = startAt
            resumePlayingHeaders = headers
            resumeVersionOptions = []
            resumeVersionSelectionKey = key
            resumePlayingURL = IdentifiableURL(url: resolved)
            isPlaying = true
        }
    }

    // MARK: - Content
    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneContent
        } else {
            legacyContent
        }
        #else
        legacyContent
        #endif
    }

    #if os(iOS)
    private var phoneExtraRows: [PhoneRow] {
        var rows: [PhoneRow] = []
        // Android's For You: Ready to Watch, Recommended for You, the discover rows and New in
        // Your Library, then My Requests.
        if showsServerRows && requestRows.ready {
            rows.append(PhoneRow(id: "ready") { AnyView(MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .ready)) })
        }
        if showsRecommended {
            rows.append(PhoneRow(id: "recommended") {
                AnyView(posterShelf(title: "Recommended for You", items: recommendedRow))
            })
        }
        if showsCollections {
            rows.append(PhoneRow(id: "collections") {
                AnyView(collectionsRow)
            })
        }
        if showsServerRows {
            rows.append(PhoneRow(id: "mediaserver") { AnyView(MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .discover)) })
        }
        if showsServerRows && requestRows.waiting {
            rows.append(PhoneRow(id: "waiting") { AnyView(MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .waiting)) })
        }
        return rows
    }
    #endif

    #if os(iOS)
    /// Phone: the shared media page (Logan 2026-09-09, one template for
    /// Movies, TV Shows and DVR). This view only supplies data and cards.
    private var phoneContent: some View {
        let grid = gridList
        let gridCount = grid.count
        let watchlistPages = watchlistItems.map { MoviesHeroPage(item: $0, progress: nil) }
        return VStack(spacing: 0) {
            if !hiddenGroups.isEmpty && searchText.isEmpty {
                hiddenGroupsBanner
            }
            PhoneMediaPage(
                decks: !showsDecks ? [] : [
                    PhoneDeck(title: "Continue Watching", cards: heroPages.map { page in
                        PhoneDeckCard(id: page.id) { AnyView(phoneHero(page, inWatchlistDeck: false)) }
                    }),
                    PhoneDeck(title: "Watchlist", cards: watchlistPages.map { page in
                        PhoneDeckCard(id: "wl-" + page.id) { AnyView(phoneHero(page, inWatchlistDeck: true)) }
                    }),
                ],
                rows: phoneExtraRows,
                showsLibrary: showsLibrary,
                headerTitle: isSearching ? "Results" : libraryTitle,
                headerCount: headerCount(grid),
                headerIsUpdating: !isSearching && isUpdatingLibrary,
                search: PhoneSearch(isActive: $showSearchField, text: $searchText,
                                    placeholder: "Search \(kindLower)", onClose: clearSearch),
                searchExtras: phoneSearchExtras,
                sortMenu: {
                    AnyView(ForEach(MoviesSortOrder.allCases, id: \.self) { order in
                        Button { sortOrderRaw = order.rawValue } label: {
                            if order == sortOrder { Label(order.label, systemImage: "checkmark") } else { Text(order.label) }
                        }
                    })
                },
                onFilter: { showManageGroups = true },
                headerLead: headerShowsPickChip ? { AnyView(pickChipLead) } : nil,
                browseMenu: canBrowseBy ? { AnyView(browseByChoices(grouped: true)) } : nil,
                pills: collectionActive || brandActive ? [] : genrePills,
                selectedPill: $selectedGenre,
                itemCount: gridCount,
                cell: { index in
                    let item = grid[index]
                    return AnyView(
                        gridPoster(item)
                        .buttonStyle(.plain)
                        .contextMenu { gridMenu(item) }
                    )
                },
                emptyView: pickLabel != nil ? {
                    AnyView(collectionStatusView)
                } : isSearching && !isSearchingLibrary ? {
                    AnyView(Text("No results").scaledFont(.labelMedium.subtext()).foregroundColor(Color.contrastText(.textTertiary)))
                } : nil,
                railLetters: railLetters,
                railTarget: { letter in firstGridID(for: letter) },
                // Under titles only, not under a spinner or an empty grid.
                footer: TMDBPosters.isEnabled && gridCount > 0
                    ? { AnyView(TMDBAttributionView(style: .long)) }
                    : nil,
                owningTab: kind == .series ? .tvShows : .movies,
                isAtRoot: isAtRoot
            )
        }
    }

    private func phoneHero(_ page: MoviesHeroPage, inWatchlistDeck: Bool) -> some View {
        let saved = watchlistEntries.contains { $0.vodID == page.item.id
            && ($0.serverID == nil || $0.serverID == page.item.serverID.uuidString) }
        return MoviesHero(
            item: page.item,
            progress: page.progress,
            backdropOverride: page.backdropOverride,
            headers: page.artHeaders ?? dispatcharrHeaders,
            plex: page.plex,
            onPrimary: { heroPrimary(page) },
            onPlayFromStart: { heroFromStart(page) },
            onDetails: { heroDetails(page) },
            onRemove: (!inWatchlistDeck && page.hasProgress) ? { heroRemove(page) } : nil,
            isOnWatchlist: inWatchlistDeck ? true : saved,
            onToggleWatchlist: page.plexOnly ? nil : { WatchlistManager.toggle(page.item) },
            primaryFocusID: page.id
        )
    }

    private var phoneSearchExtras: [PhoneRow] {
        var rows: [PhoneRow] = []
        if let who = personMatchName {
            rows.append(PhoneRow(id: "person") {
                AnyView(Text("Includes titles with \(who)")
                    .scaledFont(.labelMedium.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .padding(.horizontal, 16))
            })
        }
        let ids = providerNames.keys.sorted()
        if ids.count >= 2 {
            rows.append(PhoneRow(id: "providers") {
                AnyView(ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        MediaGenrePill(label: "All Providers", isSelected: selectedProviderID == nil) { selectProvider(nil) }
                        ForEach(ids, id: \.self) { pid in
                            MediaGenrePill(label: providerNames[pid] ?? "Provider \(pid)", isSelected: selectedProviderID == pid) {
                                selectProvider(selectedProviderID == pid ? nil : pid)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                })
            })
        }
        if isSearchingLibrary {
            rows.append(PhoneRow(id: "searching") {
                AnyView(HStack(spacing: 10) {
                    ProgressView().tint(.accentPrimary)
                    Text("Searching server…").scaledFont(.labelMedium.subtext()).foregroundColor(Color.contrastText(.textTertiary))
                }
                .padding(.horizontal, 16))
            })
        }
        return rows
    }

    private var hiddenGroupsBanner: some View {
        HStack(spacing: 6) {
            Text("\(hiddenGroups.count) group\(hiddenGroups.count == 1 ? "" : "s") hidden")
                .scaledFont(.labelMedium.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
            Button {
                hiddenGroups.removeAll()
                HiddenGroupsStore.save(hiddenGroups, forKey: hiddenGroupsKey)
            } label: {
                Text("Show All").scaledFont(.labelMedium).foregroundColor(Color.contrastText(.accentPrimary))
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
    #endif

    private var legacyContent: some View {
        VStack(spacing: 0) {
            // Hidden groups indicator
            if !hiddenGroups.isEmpty && searchText.isEmpty {
                HStack(spacing: 6) {
                    Text("\(hiddenGroups.count) group\(hiddenGroups.count == 1 ? "" : "s") hidden")
                        .scaledFont(.labelMedium.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                    Button {
                        hiddenGroups.removeAll()
                        HiddenGroupsStore.save(hiddenGroups, forKey: hiddenGroupsKey)
                    } label: {
                        Text("Show All")
                            .scaledFont(.labelMedium)
                            .foregroundColor(Color.contrastText(.accentPrimary))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                #if os(tvOS)
                .focusSection()
                #endif
            }

                GeometryReader { outer in
                ScrollViewReader { proxy in
                ZStack(alignment: .topLeading) {
                ScrollView {
                    VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("movies-top")
                    #if os(tvOS)
                    // The tab bar's reserved top inset as plain content (the
                    // ScrollView ignores the top safe area). FIXED height:
                    // animating it to zero when the bar hid shifted the whole
                    // content and re-laid out the grid on every frame of that
                    // animation, exactly while the focus engine was scrolling
                    // from the carousel to the tiles (Logan 2026-09-03:
                    // "that small section stutters"). Content scrolls under
                    // the bar region regardless, so nothing is lost.
                    Color.clear.frame(height: outer.safeAreaInsets.top)
                        .onAppear { geometryBox.viewportHeight = outer.size.height }
                    #endif
                    // Search replaces only the library grid (Logan
                    // 2026-09-04); the hero and shelves stay put and the
                    // header with the field is never re-created mid-typing.
                    Group {
                        VStack(alignment: .leading, spacing: sectionSpacing) {
                            #if os(iOS)
                            if UIDevice.current.userInterfaceIdiom == .phone {
                                // Header at DVR's height: measured 131 vs 104
                                // (2026-09-09), so 22 pt of spacer and the
                                // scroll view's implicit spacing come off.
                                Color.clear.frame(height: 3)
                            }
                            #endif
                            // Continue Watching IS the hero: one page per title
                            // in progress (Logan 2026-09-03), so the separate
                            // poster row is gone from this tab.
                            let pages = showsDecks ? heroPages : []
                            #if os(tvOS)
                            // TV: a poster shelf like the Watchlist (Android TV parity, 2026-12-15):
                            // one banner per title took a whole screen. A click opens Details; a
                            // long press offers Resume, Play from Beginning and Remove.
                            if !pages.isEmpty {
                                continueShelf(pages)
                                    .padding(.leading, contentLeadingInset)
                            }
                            #else
                            if !pages.isEmpty {
                                // Section header above the hero (Logan
                                // 2026-09-11), styled and inset exactly like
                                // the shelf titles below ("Watchlist"), with a
                                // shelf's title-to-cards gap under it. Only
                                // for the Continue Watching hero: the library
                                // fallback page (newest addition) carries no
                                // progress and was never labeled.
                                VStack(alignment: .leading, spacing: shelfTitleSpacing) {
                                if heroIsContinueWatching {
                                    Text("Continue Watching")
                                        .scaledFont(.headlineSmall)
                                        .foregroundColor(.textPrimary)
                                        .padding(.horizontal, 16)
                                        .padding(.leading, contentLeadingInset)
                                }
                                MoviesHeroCarousel(
                                    pages: pages,
                                    headers: dispatcharrHeaders,
                                    focusRequest: heroFocusRequestBinding,
                                    restoreRequest: Binding(get: { heroRestoreRequest },
                                                            set: { heroRestoreRequest = $0 }),
                                    onHeroFocusChange: { focused in
                                        #if os(tvOS)
                                        heroHasFocus = focused
                                        guard focused else { return }
                                        tabBarOnScreen = TVFocusBridge.isTabBarOnScreen(preferredTitle: tab.title)
                                        // Any hero button gaining focus while the
                                        // page is scrolled brings the page back to
                                        // the top, focus staying on that button
                                        // (Logan 2026-09-04: Up from Search should
                                        // scroll up AND land on the hero button).
                                        if !tabBarOnScreen, !scrollToTopInFlight {
                                            let y = geometryBox.contentOffsetY
                                            scrollToTopInFlight = true
                                            if y < deepJumpThreshold {
                                                // Short hop (shelf -> hero): the reader
                                                // scroll animates in step with the focus
                                                // engine's own scroll; the position scroll
                                                // snapped here (Logan 2026-09-04).
                                                withAnimation(.easeInOut(duration: 0.35)) {
                                                    proxy.scrollTo("movies-top", anchor: .top)
                                                }
                                            } else {
                                                withAnimation(.smooth(duration: 0.45)) {
                                                    scrollContent(toY: 0)
                                                }
                                            }
                                            // Bar back at once: waiting for the
                                            // scroll left a 0.6 s window where a
                                            // quick second Up was swallowed by the
                                            // top strip (trace 2026-09-04 15:12).
                                            tvTabBarHidden = false
                                            waitForTabBarOnScreen()
                                        }
                                        #endif
                                    },
                                    onPrimary: { heroPrimary($0) },
                                    onPlayFromStart: { heroFromStart($0) },
                                    onDetails: { heroDetails($0) },
                                    onRemove: { heroRemove($0) },
                                    isOnWatchlist: { page in
                                        watchlistEntries.contains { $0.vodID == page.item.id
                                            && ($0.serverID == nil || $0.serverID == page.item.serverID.uuidString) }
                                    },
                                    onToggleWatchlist: { page in if !page.plexOnly { WatchlistManager.toggle(page.item) } }
                                )
                                #if os(tvOS)
                                .focusSection()
                                #endif
                                }
                            }
                            #endif

                            #if os(tvOS)
                            // TV with no views: Collections follow Continue Watching, ahead of the
                            // Watchlist and Recommended, as on every AerioTV TV app.
                            if showsCollections {
                                collectionsRow
                                    .padding(.leading, contentLeadingInset)
                            }
                            #endif
                            // For You, as on Android: what is ready to watch right after Continue
                            // Watching.
                            if showsServerRows && requestRows.ready {
                                MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .ready)
                                    .padding(.leading, contentLeadingInset)
                            }
                            let watchlist = showsDecks && !watchlistAfterServerRows ? watchlistItems : []
                            if !watchlist.isEmpty {
                                #if os(iOS)
                                if UIDevice.current.userInterfaceIdiom == .phone {
                                    // Phone: the Watchlist is a second card deck, same
                                    // cards and gestures as Continue Watching (Logan
                                    // 2026-09-05).
                                    Text("Watchlist")
                                        .scaledFont(.headlineSmall)
                                        .foregroundColor(.textPrimary)
                                        .padding(.horizontal, 16)
                                    MoviesHeroCarousel(
                                        pages: watchlist.map { MoviesHeroPage(item: $0, progress: nil) },
                                        headers: dispatcharrHeaders,
                                        onPrimary: { heroPrimary($0) },
                                        onPlayFromStart: { playMovie($0.item, resumePositionMs: 0) },
                                        onDetails: { navPath.append($0.item) },
                                        onRemove: { _ in },
                                        isOnWatchlist: { _ in true },
                                        onToggleWatchlist: { page in WatchlistManager.toggle(page.item) }
                                    )
                                    .background(GeometryReader { g in
                                        Color.clear.onAppear { geometryBox.watchlistShelfHeight = g.size.height }
                                            .onChange(of: g.size.height) { _, h in geometryBox.watchlistShelfHeight = h }
                                    })
                                } else {
                                    posterShelf(title: "Watchlist", items: watchlist)
                                        .padding(.leading, contentLeadingInset)
                                        .background(GeometryReader { g in
                                            Color.clear.onAppear { geometryBox.watchlistShelfHeight = g.size.height }
                                                .onChange(of: g.size.height) { _, h in geometryBox.watchlistShelfHeight = h }
                                        })
                                }
                                #else
                                posterShelf(title: "Watchlist", items: watchlist)
                                    .padding(.leading, contentLeadingInset)
                                    .background(GeometryReader { g in
                                        Color.clear.onAppear { geometryBox.watchlistShelfHeight = g.size.height }
                                            .onChange(of: g.size.height) { _, h in geometryBox.watchlistShelfHeight = h }
                                    })
                                #endif
                            }
                            if showsRecommended {
                                posterShelf(title: "Recommended for You", items: recommendedRow)
                                    .padding(.leading, contentLeadingInset)
                            }
                            #if !os(tvOS)
                            if showsCollections {
                                collectionsRow
                                    .padding(.leading, contentLeadingInset)
                            }
                            #endif
                            // No Recently Added shelf (Logan 2026-09-04): the Watchlist
                            // is the one shelf under the hero. recentlyAdded still
                            // feeds the hero's fallback page.

                            if showsServerRows {
                                MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .discover)
                                    .padding(.leading, contentLeadingInset)
                            }
                            #if os(tvOS)
                            // TV For You: the Watchlist comes after what is ready, recommended,
                            // popular and new.
                            if watchlistAfterServerRows && !watchlistItems.isEmpty {
                                posterShelf(title: "Watchlist", items: watchlistItems)
                                    .padding(.leading, contentLeadingInset)
                                    .background(GeometryReader { g in
                                        Color.clear.onAppear { geometryBox.watchlistShelfHeight = g.size.height }
                                            .onChange(of: g.size.height) { _, h in geometryBox.watchlistShelfHeight = h }
                                    })
                            }
                            #endif
                            // What is still waiting goes to the bottom of For You.
                            if showsServerRows && requestRows.waiting {
                                MediaForYouRows(kind: mediaKind, playlist: playlistLookup, part: .waiting)
                                    .padding(.leading, contentLeadingInset)
                            }
                            if showsLibrary {
                            let grid = gridList
                            let gridCount = grid.count
                            libraryHeader(title: isSearching ? "Results" : libraryTitle,
                                          count: headerCount(grid), showPills: !isSearching && !collectionActive && !brandActive,
                                          onTitleTap: {
                                              // Phone (Logan 2026-09-05): the title scrolls the
                                              // library to the top of the page, rail and all.
                                              withAnimation(.easeInOut(duration: 0.55)) {
                                                  proxy.scrollTo("movies-library", anchor: .top)
                                              }
                                          })
                                .id("movies-library")
                                .padding(.leading, contentLeadingInset)
                                #if os(iOS)
                                .onChange(of: scrollToLibraryTick) { _, _ in
                                    withAnimation(.easeInOut(duration: 0.45)) {
                                        proxy.scrollTo("movies-library", anchor: .top)
                                    }
                                }
                                #endif
                            if isSearching {
                                if let who = personMatchName {
                                    Text("Includes titles with \(who)")
                                        .scaledFont(.labelMedium.subtext())
                                        .foregroundColor(Color.contrastText(.textTertiary))
                                        .padding(.horizontal, 16)
                                        .padding(.leading, contentLeadingInset)
                                }
                                providerPills
                                    .padding(.leading, contentLeadingInset)
                                if isSearchingLibrary {
                                    HStack(spacing: 10) {
                                        ProgressView().tint(.accentPrimary)
                                        Text("Searching server…")
                                            .scaledFont(.labelMedium.subtext())
                                            .foregroundColor(Color.contrastText(.textTertiary))
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.leading, contentLeadingInset)
                                }
                            }
                            if pickLabel != nil, pickLoading || grid.isEmpty {
                                collectionStatusView
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                                    .padding(.leading, contentLeadingInset)
                            }
                            if isSearching && !isSearchingLibrary && gridCount == 0 {
                                Text("No results")
                                    .scaledFont(.labelMedium.subtext())
                                    .foregroundColor(Color.contrastText(.textSecondary))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                                    .padding(.leading, contentLeadingInset)
                            }
                            railCatcherAndGrid(grid)
                                .background(GeometryReader { g in
                                    Color.clear.preference(
                                        key: GridTopKey.self,
                                        value: g.frame(in: .named("moviesScroll")).minY.rounded())
                                })
                            // TMDB asks for the logo and the required line
                            // wherever their data or images are shown, so it
                            // rides under the library grid as well as on the
                            // detail page. Appended only: no focus or scroll
                            // behavior changes.
                            if TMDBPosters.isEnabled && gridCount > 0 {
                                TMDBAttributionView(style: .long)
                                    .padding(.horizontal, 18)
                                    .padding(.leading, contentLeadingInset)
                                    .padding(.bottom, 24)
                            }
                            }
                        }
                    }

                    #if os(iOS)
                    Color.clear.frame(height: 96)
                    #endif
                    }
                }
                // Alphabet rail: pinned to the leading edge, jumps the
                // library grid to the first title for a letter.
                .coordinateSpace(name: "moviesScroll")
                .scrollPosition(scrollPositionBinding)
                .onChange(of: scrollPositionTick) { _, _ in }
                #if os(iOS)
                // iPad: re-tapping the tab you are already on takes the page
                // back to the top (phone does the same through
                // PhoneMediaPage). Skipped while a detail is pushed - that
                // re-tap is UIKit's pop.
                .onReceive(
                    NotificationCenter.default.publisher(for: .aerioTabReselected)
                ) { note in
                    let tab: AppTab = kind == .series ? .tvShows : .movies
                    guard isAtRoot,
                          (note.userInfo?["tab"] as? String) == tab.rawValue else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { scrollContent(toY: 0) }
                }
                #endif
                .onPreferenceChange(GridTopKey.self) { gridTopY in
                    guard let gridTopY else { return }
                    geometryBox.gridTopVisible = gridTopY
                    #if os(tvOS)
                    let top = max(railCenteredTop(in: outer.size.height + outer.safeAreaInsets.top),
                                  gridTopY + railGridOffset)
                    if railTop != top { railTop = top }
                    #else
                    // Phone: parked at the vertical centre of the right edge,
                    // shown only once the library header has scrolled past
                    // the top so the grid owns the display (Logan 2026-09-05),
                    // fading out again when the hero or shelves come back.
                    // Centered on the VISIBLE grid, not the screen: while the
                    // library header is still on screen the rail moves down
                    // by half of it (Logan 2026-09-05). An offset, so it can
                    // never feed back into layout.
                    // State writes here re-render the whole tab, so they run
                    // only when something visible changes: the rail's park
                    // position is updated in 4pt steps and only while the
                    // rail is (about to be) shown; never while searching.
                    // Written every frame, it capped scrolling at ~40 layout
                    // passes a second (Logan 2026-09-09, probe).
                    let want = gridTopY <= 110 && searchText.isEmpty
                    // No global animation transaction here: the rail animates
                    // itself (see railMounted). A withAnimation around this
                    // write animated the scroll view's own pending layout.
                    // Writes go to the rail's own observable so only the fade
                    // wrapper re-renders; the park offset is set once when the
                    // rail appears. railTop (@State) is written a single time
                    // so the shared mount condition holds; railVisible is
                    // unused on the phone.
                    let rail = geometryBox.phoneRail
                    if want != rail.visible {
                        if want { rail.top = (max(0, gridTopY) / 8).rounded() * 4 }
                        rail.visible = want
                    }
                    if railTop == nil { railTop = 0 }
                    #endif
                }
                #if os(tvOS)
                // Menu while the tab bar is hidden: back to the top and
                // bring the bar back, instead of the TabView's default
                // handling (which landed on the default tab). With the bar
                // showing, Menu is left alone so it focuses the bar as usual.
                // Always attached: toggling the handler on and off let a
                // later press reach BOTH this and the TabView's handler
                // (scrolled to top, then switched to Live TV). When there
                // is nothing to scroll, the press is forwarded to the
                // tab-level routing by notification.
                .onExitCommand {
                    // The open search field is this view's own overlay:
                    // close it (focus the circle FIRST; removing the field
                    // while it held focus parked focus on the hero, whose
                    // scroll-to-top rule fired). Everything else is routed
                    // by HomeView.handleMenuPress, which sees every press
                    // regardless of which handler UIKit delivers it to.
                    if showSearchField {
                        clearSearch()
                    } else {
                        NotificationCenter.default.post(name: .aerioTabMenuPassthrough, object: nil)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .aerioTabScrollToTop)) { note in
                    // Tagged with the tab: both VOD tabs stay mounted.
                    guard (note.userInfo?["tab"] as? String) == tab.rawValue else { return }
                    if showSearchField {
                        clearSearch()
                    } else if tvTabBarHidden || !heroHasFocus {
                        // Focus the hero; its focus-gain handler scrolls the
                        // page to the top when scrolled (one scroll path).
                        heroFocusRequest = true
                    }
                    // On the hero with the bar visible: nothing. Focus cannot
                    // be moved into the TabView's bar programmatically on
                    // tvOS 27 (pill, its container, the UITabBar and the
                    // UITabBarController all refuse requestFocusUpdate,
                    // verified 2026-09-04); Up reaches the pill natively.
                }
                // The Watchlist shelf appearing above the grid pushed the
                // page content down under a fixed offset, which read as an
                // auto-scroll up (Logan 2026-09-04). Offset by the shelf's
                // height so the focused poster stays put.
                .onChange(of: watchlistItems.isEmpty) { wasEmpty, isEmpty in
                    guard wasEmpty, !isEmpty, geometryBox.contentOffsetY > 0 else { return }
                    DispatchQueue.main.async {
                        let h = geometryBox.watchlistShelfHeight
                        guard h > 0 else { return }
                        var t = Transaction(); t.disablesAnimations = true
                        withTransaction(t) {
                            // Shelf height plus the VStack gap it adds.
                            scrollContent(toY: geometryBox.contentOffsetY + h + sectionSpacing)
                        }
                    }
                }
                // Player dismissed at the top of the tab: tvOS was re-seating
                // focus on the rail's # with no way out. Put it on the hero.
                .onChange(of: isPlaying) { _, playing in
                    guard isSelected, !playing, !tvTabBarHidden, navPath.isEmpty else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        heroFocusRequest = true
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    geo.contentOffset.y
                } action: { _, y in
                    geometryBox.contentOffsetY = y
                    // Hide as soon as the content moves so the bar, its
                    // reserved inset, and the nav circles leave together
                    // (Logan 2026-09-03: the circles lagged behind the bar).
                    // Hide only once the hero has scrolled away (header and
                    // grid): while the hero is on screen the bar stays, so Up
                    // from any hero button reaches the Movies pill directly
                    // (a hidden bar was unreachable from two of the three
                    // buttons, Logan 2026-09-03). 560 = top inset + hero.
                    // Hiding re-lays out the TabView; doing that while the
                    // focus-driven scroll is still moving read as jitter
                    // (Logan 2026-09-04), so the hide waits for the scroll
                    // to settle. Showing is immediate (the top strip and
                    // hero focus handle their own sequencing).
                    let hide = y > heroHideThreshold
                    wantsTabBarHidden = hide
                    // Flag the intent at once: HomeView's parked-bar heal
                    // (2.5 s after a tab switch) remounted the TabView
                    // while the hide was still deferred (trace 2026-09-04
                    // 15:16, "forced back up to the Movies tab").
                    // Assign only on change: a @Published write fires
                    // objectWillChange even for an equal value, and this
                    // ran per scroll frame, re-rendering HomeView's TabView
                    // and every guide cell (Time Profiler 2026-09-04 15:48:
                    // main thread saturated by GuideProgramButton.body
                    // while scrolling posters).
                    let wantHidden = hide || tvTabBarHidden
                    if TVTabBarScrollState.shared.isHidden != wantHidden {
                        TVTabBarScrollState.shared.isHidden = wantHidden
                    }
                    if !hide, tvTabBarHidden {
                        tvTabBarHidden = false
                    } else if hide, !tvTabBarHidden, scrollIsIdle {
                        tvTabBarHidden = true
                    }
                }
                .onScrollPhaseChange { _, phase in
                    scrollIsIdle = phase == .idle
                    if phase == .idle, wantsTabBarHidden, !tvTabBarHidden {
                        tvTabBarHidden = true
                    }
                    if phase == .idle, !tvTabBarHidden { applyPendingDerived() }
                }
                .ignoresSafeArea(.container, edges: .top)
                .onChange(of: tvTabBarHidden) { _, hidden in
                    debugLog("[FOCUS] \(kindTitle) tab bar hidden -> \(hidden) y=\(Int(geometryBox.contentOffsetY)) wants=\(wantsTabBarHidden) idle=\(scrollIsIdle)")
                    let wantHidden = hidden || wantsTabBarHidden
                    if TVTabBarScrollState.shared.isHidden != wantHidden {
                        TVTabBarScrollState.shared.isHidden = wantHidden
                    }
                    if !hidden { applyPendingDerived() }
                }
                .onChange(of: gridFocus) { _, id in
                    if let id { lastGridFocus = id }
                    updateRailVisibility()
                }

                .onDisappear {
                    TVTabBarScrollState.shared.isHidden = false
                    barPollTask?.cancel()
                    scrollToTopInFlight = false
                }
                #endif

                #if os(tvOS)
                // Fixed strip at the very top of the screen while a hero
                // button has focus: Up from ANY hero button, at any scroll
                // position, hits this guide and is redirected to the Movies
                // pill (tvOS expands the collapsed bar as it takes focus).
                // Stays mounted while the catcher itself holds focus: the
                // strip vanished mid-handoff (hero focus already nil), focus
                // went to nil and tvOS re-seated it on the rail (trace
                // 2026-09-04 14:10).
                // Only while a hero button has focus AND the TabView has slid
                // its bar off screen (content scrolled). With the bar on
                // screen tvOS reaches it natively from every hero button
                // (first test 2026-09-04); anything placed above the hero in
                // that state broke the native hop (trace 14:21). Off screen,
                // nothing above can take focus, so this strip catches Up,
                // scrolls the page to the top and lands on Resume; the next
                // Up is native. Stays mounted while it holds focus.
                if (heroHasFocus && !tabBarOnScreen && !scrollToTopInFlight) || topCatcherFocused {
                    Color.clear
                        .frame(height: 8)
                        .frame(maxWidth: .infinity)
                        .ignoresSafeArea(.container, edges: .top)
                        .focusable(true)
                        .focused($topCatcherFocused)
                        .onChange(of: topCatcherFocused) { _, focused in
                            guard focused else { return }
                            scrollToTopInFlight = true
                            withAnimation(.smooth(duration: 0.45)) {
                                scrollContent(toY: 0)
                            }
                            tvTabBarHidden = false
                            // Restore at once: holding focus here while the
                            // bar slid in read as the Movies pill taking
                            // focus and losing it again (Logan 2026-09-04).
                            heroRestoreRequest = true
                            waitForTabBarOnScreen()
                        }
                }
                #endif

                // Rail: a sibling of the ScrollView, not an overlay on it and
                // not in its content, so focusing it never scrolls the grid.
                // Shown only while focus is in the grid or on the rail itself:
                // it slides in from the left edge on the first poster focus and
                // stays out of the way of the hero and shelves (Logan 2026-09-05).
                // iPhone: the rail stays MOUNTED and fades with a local
                // animation. Inserting it as a sibling with a transition
                // inside a global withAnimation caught the scroll as the pills
                // left the screen and bounced it twice at the top (Logan
                // 2026-09-09). tvOS keeps the focus-driven mount.
                #if os(tvOS)
                let railMounted = searchText.isEmpty && railTop != nil && railVisible
                #else
                let railMounted = searchText.isEmpty && railTop != nil
                #endif
                if railMounted, let railTop {
                    ZStack(alignment: .topLeading) {
                        #if os(tvOS)
                        // Invisible catcher under the letters: if the focus
                        // engine reaches this instead of a letter, focus is
                        // forwarded to #.
                        // Starts at the rail's top, not the screen top: a
                        // catcher above the letters caught Up from # and
                        // forwarded it back to # (trace 2026-09-04 14:11,
                        // an endless loop). Up from # now finds nothing and
                        // the rail's own exit takes focus to the hero.
                        // Padding goes OUTSIDE the focusable: with it
                        // inside, the focus item's frame started at the
                        // screen top (trace 2026-09-04 14:39, @80,0 72x1020)
                        // and Up from any hero button landed here.
                        Color.clear
                            .frame(width: railWidth,
                                   height: max(0, outer.size.height + outer.safeAreaInsets.top - railTop))
                            .focusable(true)
                            .focused($railCatcherFocused)
                            .onChange(of: railCatcherFocused) { _, focused in
                                if focused { railFocusRequest = "#" }
                            }
                            .padding(.top, railTop)
                        #endif
                        AlphabetRail(
                            available: railLetters,
                            focusRequest: railFocusRequestBinding,
                            onFocusChange: { focused in
                                railFocused = focused
                                updateRailVisibility()
                            },
                            onExitRight: {
                                #if os(tvOS)
                                // Return to the last focused poster only if
                                // it is still in the grid (search / genre /
                                // sort can drop it; a stale id is a silent
                                // no-op that strands focus on the rail),
                                // else the first row, which is always built.
                                // Return to the last focused poster when the
                                // grid still has rows; the id is validated by
                                // the focus engine, and a first-row fallback
                                // is always built. Never a membership scan:
                                // that would read the whole catalog.
                                let grid = gridList
                                if grid.isEmpty {
                                    heroFocusRequest = true
                                } else if let last = lastGridFocus {
                                    gridFocus = last
                                } else {
                                    gridFocus = grid[0].id
                                }
                                #endif
                            },
                            onExitUp: {
                                #if os(tvOS)
                                heroFocusRequest = true
                                #endif
                            }
                        ) { letter in
                            let found = firstGridID(for: letter)
                            debugLog("[RAIL] movies jump \(letter) id=\(found ?? "nil") pitch=\(geometryBox.rowPitch) width=\(geometryBox.gridWidth) gridTop=\(geometryBox.gridTopVisible) offset=\(geometryBox.contentOffsetY)")
                            guard let id = found,
                                  let index = Int(id.dropFirst("grid-row-".count)),
                                  index < gridList.count else { return }
                            // One row read for the landing title, not a scan.
                            let itemID = gridList[index].id
                            if geometryBox.rowPitch > 0, geometryBox.gridWidth > 0 {
                                #if os(tvOS)
                                let cols = tvGridColumns
                                #else
                                let cols = UIDevice.current.userInterfaceIdiom == .phone
                                    ? 3 : max(1, Int(geometryBox.gridWidth / 132))
                                #endif
                                let row = index / cols
                                let gridTopContent = geometryBox.gridTopVisible + geometryBox.contentOffsetY
                                let y = gridTopContent + 16 + CGFloat(row) * geometryBox.rowPitch - 24
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    scrollContent(toY: max(0, y))
                                }
                            } else {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(id, anchor: .top)
                                }
                            }
                            #if os(tvOS)
                            // Once the row is on screen, put focus on that
                            // title so the click lands the user in the grid.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                                gridFocus = itemID
                            }
                            #endif
                        }
                        .frame(width: railWidth)
                        #if os(tvOS)
                        .padding(.top, railTop)
                        #else
                        // Offset, not padding: padding made the rail column
                        // taller than the scroll area, which shifted the
                        // scroll view's coordinate space by the top safe
                        // area, which moved the grid-top preference, which
                        // moved railTop again: an infinite layout loop that
                        // froze the phone (log 2026-09-05 18:13, gridTopY
                        // flipping 350 / 514 every frame).
                        // Centered by frame alignment (Logan 2026-09-05), not
                        // by an offset from the top.
                        // Real layout inside a FIXED-height box, not .offset:
                        // an offset rail drew in the right place but its taps
                        // fell through to the poster beneath (Logan 2026-09-05,
                        // "tapping a letter opens the closest item"). The box
                        // is pinned to the scroll area's height, so the padding
                        // can never feed back into the layout (the 18:13 loop).
                        .modifier(PhoneRailFade(state: geometryBox.phoneRail,
                                                restingTop: railRestingTop(in: outer),
                                                boxWidth: outer.size.width,
                                                boxHeight: outer.size.height + outer.safeAreaInsets.top))
                        #endif
                    }
                    #if os(tvOS)
                    // Centre the rail between the display edge and the grid's
                    // first poster column (Logan 2026-09-05). The grid edge is
                    // the leading safe area + contentLeadingInset + the grid's
                    // own 16 pt, so this follows the safe area on any display.
                    .padding(.leading, max(0, (outer.safeAreaInsets.leading + contentLeadingInset + 16 - railWidth) / 2))
                    .ignoresSafeArea(.container, edges: [.top, .leading])
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    #else
                    .ignoresSafeArea(.container, edges: .top)
                    #endif
                }
                }
                }
                #if os(iOS)
                .onScrollGeometryChange(for: [CGFloat].self) { scrollGeo in
                    // Resting offset at the end of the content (measured on
                    // the iPhone 2026-09-09: content 1984, container 894,
                    // insets 49 bottom / 62 top rest at 1077).
                    [scrollGeo.contentOffset.y,
                     scrollGeo.contentSize.height - scrollGeo.containerSize.height
                        + scrollGeo.contentInsets.bottom - scrollGeo.contentInsets.top]
                } action: { old, new in
                    guard UIDevice.current.userInterfaceIdiom == .phone else { return }
                    let oldY = old[0], y = new[0], maxY = new[1]
                    // Rubber-band past the end: the content moves up as it
                    // springs back, which read as a scroll-up and brought the
                    // bar back mid-bounce; the bar's inset then re-laid the
                    // grid out, the "re-grab" at the bottom of the results
                    // (Logan 2026-09-09). No bar changes while overscrolled.
                    if y > maxY - 1 || oldY > maxY - 1 { return }
                    if let hidden = tabBarTracker.update(oldY: oldY, newY: y,
                                                         hidden: gridTabBarHidden) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            gridTabBarHidden = hidden
                        }
                    }
                }
                .onScrollPhaseChange { _, phase in
                    scrollIsIdle = phase == .idle
                    if phase == .idle { applyPendingDerived() }
                }
                .scrollAwayTabBar(collapsed: gridTabBarHidden)
                .ignoresSafeArea(.container, edges: .bottom)
                .aerioContentUnderTabBar()
                .aerioNoTopScrollEdge()
                #endif
            }
        }
    }

    #if os(iOS)
    /// Top padding that centers the rail in the scroll area (the box spans
    /// the top safe area too); `railTop` then moves it down by half of the
    /// visible library header.
    private func railRestingTop(in outer: GeometryProxy) -> CGFloat {
        max(0, (outer.size.height + outer.safeAreaInsets.top - AlphabetRail.totalHeight) / 2)
    }
    #endif

    /// Where the rail parks once the grid has scrolled under it: centered
    /// vertically in the scroll area.
    private func railCenteredTop(in height: CGFloat) -> CGFloat {
        // Sits a little below true center (Logan 2026-09-03): the eye reads
        // the rail against the poster rows, which start below the top edge.
        #if os(tvOS)
        return max(8, (height - AlphabetRail.totalHeight) / 2 + 80)
        #else
        return max(8, (height - AlphabetRail.totalHeight) / 2)
        #endif
    }

    /// Grid padding (16) plus the card style's own inset so the first
    /// letter lines up with the first poster's top edge.
    /// Show at once when focus enters the grid or rail; hide after a short
    /// grace so the grid -> rail handoff (gridFocus nil, then the letter
    /// focuses) does not unmount the rail mid-hop.
    private func updateRailVisibility() {
        #if os(tvOS)
        let want = gridFocus != nil || railFocused
        railHideTask?.cancel()
        if want {
            if !railVisible { withAnimation(.easeOut(duration: 0.3)) { railVisible = true } }
        } else if railVisible {
            railHideTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, gridFocus == nil, !railFocused else { return }
                withAnimation(.easeIn(duration: 0.2)) { railVisible = false }
            }
        }
        #endif
    }

    private var railGridOffset: CGFloat {
        #if os(tvOS)
        return 24
        #else
        return 16
        #endif
    }

    private var railWidth: CGFloat {
        #if os(tvOS)
        return 72
        #else
        // Narrow lane at the screen edge: it only needs to be tappable
        // (Logan 2026-09-09), and the grid no longer reserves room for it.
        return 14
        #endif
    }

    /// Leading inset for shelves, header and grid. tvOS: 0, the rail lives
    /// in the 80 pt safe-area margin so the content lines up with the hero
    /// card's left edge (Logan 2026-09-04). iOS keeps the rail's width.
    private var contentLeadingInset: CGFloat {
        #if os(tvOS)
        // Lines the shelves, header and grid up with the hero COPY (Resume
        // button), not the faded card edge: hero inset 16 + copy inset 44,
        // minus the 16 each section already pads (Logan 2026-09-04).
        return 44
        #else
        // The phone rail overlays the right edge and only while the grid
        // fills the display, so the content reserves nothing for it.
        return 0
        #endif
    }

    /// Letters that have at least one title in the library grid (cached).
    private var railLetters: Set<String> {
        if collectionActive || brandActive { return [] }
        if let merged = mergedLibrary { return merged.railLetters }
        return derived.railLetters
    }

    /// The library with the Plex-only tiles in it, while it is the grid.
    private var mergedLibrary: MediaGridList? {
        guard !isSearching, !collectionActive, !brandActive, libraryTakesPlexCards, !plexCards.isEmpty,
              let merged = libraryMerged, merged.base === derived.library else { return nil }
        return merged
    }

    /// Grid row id of the first title in this letter's bucket (cached).
    private func firstGridID(for letter: String) -> String? {
        if collectionActive || brandActive { return nil }
        if let merged = mergedLibrary { return merged.firstAnchorByLetter[letter] }
        return derived.firstGridID[letter]
    }

    private var sectionSpacing: CGFloat {
        #if os(tvOS)
        return 28
        #else
        return 18
        #endif
    }

    #if os(tvOS)
    private var railFocusRequestBinding: Binding<String?> {
        Binding(get: { railFocusRequest }, set: { railFocusRequest = $0 })
    }

    private var heroFocusRequestBinding: Binding<Bool> {
        Binding(get: { heroFocusRequest }, set: { heroFocusRequest = $0 })
    }

    /// Clears the catcher-strip state once the tab bar is back on screen
    /// after a scroll-to-top (the bar slides in over a few frames). One
    /// cancellable task; cancelled on disappear so it never outlives the
    /// view. Focus is NOT moved here: requestFocusUpdate(to: UITabBarButton)
    /// never took, the next Up reaches the pill natively once the strip is
    /// gone.
    private func waitForTabBarOnScreen() {
        barPollTask?.cancel()
        barPollTask = Task { @MainActor in
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                if TVFocusBridge.isTabBarOnScreen(preferredTitle: tab.title) {
                    tabBarOnScreen = true
                    break
                }
            }
            scrollToTopInFlight = false
        }
    }


    /// Search field (when open) and the Search, Sort, Manage Groups circles.
    /// Lives in the library header now (Logan 2026-09-03).
    private var tvHeaderControls: some View {
        HStack(spacing: 14) {
            if showSearchField {
                // Same UIKit-backed field Settings uses: transparent, never
                // paints the system white focus platter. The box below is
                // the resting shape and the accent ring is the focus state.
                DarkFocusTextFieldRepresentable(
                    text: $searchText,
                    placeholder: "Search \(kindLower)",
                    isSecure: false,
                    fontSize: 24,
                    verticalInset: 6,
                    onFocusChange: { searchFieldFocused = $0 }
                )
                .frame(width: 380, height: 60)
                .clipShape(Capsule())
                // Capsule, same height as the action circles beside it.
                .background(Capsule().fill(Color.elevatedBackground))
                .overlay(
                    Capsule()
                        .stroke(Color.accentPrimary, lineWidth: searchFieldFocused ? 3 : 0)
                        .animation(.easeInOut(duration: 0.15), value: searchFieldFocused)
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            TVNavActionCircle(systemImage: "magnifyingglass", label: "Search",
                              isSelected: showSearchField) {
                withAnimation(.spring(response: 0.25)) {
                    showSearchField.toggle()
                    if !showSearchField { searchText = "" }
                }
            }
            .focused($searchCircleFocused)
            // Only with typed words: a picked collection clears from its own chip, or the
            // holiday in season from its lit chip in the views row.
            if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                // Cancel: one press clears the query (it took reopening the
                // field and deleting the text, Logan 2026-09-04).
                TVNavActionCircle(systemImage: "xmark", label: "Clear Search") {
                    clearSearch()
                }
            }
            TVNavActionCircle(systemImage: "arrow.up.arrow.down", label: "Sort") {
                showSortMenu = true
            }
            TVNavActionCircle(systemImage: "line.3.horizontal.decrease",
                              label: "Manage Groups",
                              isSelected: !hiddenGroups.isEmpty || !disabledProviders.isEmpty) {
                showFilterMenu = true
            }
            if canBrowseBy {
                // Android TV: a pill with the grid glyph after the circles, not another circle.
                Button { showBrowseBy = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 22, weight: .medium))
                        Text(BrowseCopy.browseBy).scaledFont(.system(size: 22, weight: .medium))
                    }
                }
                .buttonStyle(MoviesPillStyle(isSelected: false))
                .accessibilityLabel(BrowseCopy.browseBy)
            }
        }
        .confirmationDialog(BrowseCopy.browseBy, isPresented: $showBrowseBy, titleVisibility: .visible) {
            browseByChoices(grouped: false)
            Button("Cancel", role: .cancel) {}
        }
        // Native tvOS action list, same surface as the multiview tile menus.
        .confirmationDialog("Sort \(kindTitle)", isPresented: $showSortMenu, titleVisibility: .visible) {
            ForEach(MoviesSortOrder.allCases, id: \.self) { order in
                Button(order == sortOrder ? "\(order.label)  \u{2713}" : order.label) {
                    sortOrderRaw = order.rawValue
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        // Filter page: Providers (Dispatcharr Direct Connect) + Groups tabs
        // (Logan 2026-09-04); replaced the single-list action sheet.
        .fullScreenCover(isPresented: $showFilterMenu) {
            // Popup, not a page (Logan 2026-09-04): the cover keeps focus
            // inside the panel; its background is cleared so the tab shows
            // through under a dim, and the panel itself is glass.
            MoviesFilterPage(
                providerNames: providerNames,
                disabledProviders: $disabledProviders,
                groups: groupsForEnabledProviders,
                hiddenGroups: $hiddenGroups,
                hiddenCategoryAvailable: hasHiddenTitles,
                hiddenCategoryOn: hiddenCategoryOn,
                onToggleHiddenCategory: {
                    hiddenTitles.setCategoryVisible(!hiddenCategoryOn,
                                                    type: kindString,
                                                    serverID: activeServerIDString)
                },
                onChange: {
                    HiddenGroupsStore.save(hiddenGroups, forKey: hiddenGroupsKey)
                    HiddenGroupsStore.save(disabledProviders, forKey: disabledProvidersKey)
                    if let g = selectedGenre, effectiveHiddenGroups.contains(g) { selectedGenre = nil }
                }
            )
            .presentationBackground(.clear)
        }
    }

    private func railCatcherAndGrid<C: RandomAccessCollection>(_ items: C) -> some View
    where C.Element == VODDisplayItem, C.Index == Int {
        posterGrid(items).padding(.leading, contentLeadingInset)
    }
    #else
    private var railFocusRequestBinding: Binding<String?> { .constant(nil) }
    private var heroFocusRequestBinding: Binding<Bool> { .constant(false) }

    private func railCatcherAndGrid<C: RandomAccessCollection>(_ items: C) -> some View
    where C.Element == VODDisplayItem, C.Index == Int {
        posterGrid(items).padding(.leading, contentLeadingInset)
    }
    #endif

    /// "All Movies · N" with the genre pills and, on tvOS, the search /
    /// sort / filter controls on the right.
    private func libraryHeader(title: String, count: Int, showPills: Bool,
                               onTitleTap: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                if headerShowsPickChip {
                    pickChipLead
                } else {
                // Plain text, but tappable on the phone: no button look.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title)
                        .scaledFont(.headlineSmall)
                        .foregroundColor(.textPrimary)
                    Text("\(count)")
                        .scaledFont(.labelMedium.subtext())
                        .foregroundColor(Color.contrastText(.textTertiary))
                    // The count is still growing: say so rather than let the
                    // user read a partial library as the whole one (Logan
                    // 2026-09-16, Android parity).
                    if isUpdatingLibrary { VODUpdatingBadge() }
                }
                .contentShape(Rectangle())
                #if os(iOS)
                .onTapGesture { if UIDevice.current.userInterfaceIdiom == .phone { onTitleTap?() } }
                #endif
                }
                #if os(tvOS)
                // Directly beside the title (Logan 2026-09-03), not
                // pushed to the far right.
                tvHeaderControls
                    .padding(.leading, 12)
                Spacer()
                #else
                Spacer()
                iOSHeaderControls
                #endif
            }
            .padding(.horizontal, 16)
            #if os(tvOS)
            .focusSection()
            #endif
            #if os(iOS)
            if showSearchField {
                iOSSearchField
                    .padding(.horizontal, 16)
            }
            #endif

            if showPills && !genrePills.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: pillSpacing) {
                        genrePill("All", isSelected: selectedGenre == nil) { selectedGenre = nil }
                        ForEach(genrePills, id: \.self) { g in
                            genrePill(g, isSelected: selectedGenre == g) {
                                selectedGenre = (selectedGenre == g) ? nil : g
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    #if os(tvOS)
                    .padding(.vertical, 12)
                    #endif
                }
                #if os(tvOS)
                .tvMiniPlayerClearance()
                #endif
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    #if os(iOS)
    /// Search, sort and filter beside the library title, where they act
    /// (Logan 2026-09-05: no separate row at the top).
    private var iOSHeaderControls: some View {
        HStack(spacing: 8) {
            // Android: Browse by leads the circles.
            if canBrowseBy {
                Menu { browseByChoices(grouped: true) } label: { iOSCircle("square.grid.2x2") }
                    .accessibilityLabel(BrowseCopy.browseBy)
            }
            Button {
                if showSearchField {
                    withAnimation(.spring(response: 0.3)) { clearSearch() }
                } else {
                    // Insert the field with no animation, run ONE scroll, and
                    // raise the keyboard only after the scroll has settled:
                    // the insert transition, the scroll and the keyboard
                    // avoidance all animating at once read as jitter (Logan
                    // 2026-09-09).
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { showSearchField = true }
                    DispatchQueue.main.async { scrollToLibraryTick += 1 }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { iosSearchFocused = true }
                }
            } label: { iOSCircle("magnifyingglass") }
                .accessibilityLabel(showSearchField ? "Close search" : "Search")
            Menu {
                ForEach(MoviesSortOrder.allCases, id: \.self) { order in
                    Button {
                        sortOrderRaw = order.rawValue
                    } label: {
                        if order == sortOrder {
                            Label(order.label, systemImage: "checkmark")
                        } else {
                            Text(order.label)
                        }
                    }
                }
            } label: { iOSCircle("arrow.up.arrow.down") }
            .accessibilityLabel("Sort")
            Button { showManageGroups = true } label: { iOSCircle("line.3.horizontal.decrease") }
                .accessibilityLabel("Manage Groups")
        }
    }

    /// Pill search field under the library header (phone).
    private var iOSSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .scaledFont(.system(size: 15, weight: .semibold))
                .foregroundColor(Color.contrastText(.textSecondary))
            TextField("Search \(kindLower)", text: $searchText)
                .scaledFont(.system(size: 16))
                .foregroundColor(.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($iosSearchFocused)
            // Always shown: clears the query and closes the field (Logan
            // 2026-09-09).
            Button {
                iosSearchFocused = false
                withAnimation(.spring(response: 0.25)) { clearSearch() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.system(size: 16))
                    .foregroundColor(Color.contrastText(.textSecondary))
            }
            .accessibilityLabel("Clear and close search")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .background(Capsule().fill(Color.elevatedBackground))
    }

    private func iOSCircle(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
            .foregroundColor(.textPrimary)
            .frame(width: 38, height: 38)
            .background(Circle().fill(Color.textPrimary.opacity(0.08)))
    }
    #endif

    /// Provider filter for search results. Dispatcharr Direct Connect only
    /// (the only source that says which account carries a copy); shown when
    /// the hits span more than one provider.
    @ViewBuilder
    private var providerPills: some View {
        let ids = providerNames.keys.sorted()
        if ids.count >= 2 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: pillSpacing) {
                    genrePill("All Providers", isSelected: selectedProviderID == nil) { selectProvider(nil) }
                    ForEach(ids, id: \.self) { pid in
                        genrePill(providerNames[pid] ?? "Provider \(pid)", isSelected: selectedProviderID == pid) {
                            selectProvider(selectedProviderID == pid ? nil : pid)
                        }
                    }
                }
                .padding(.horizontal, 16)
                #if os(tvOS)
                .padding(.vertical, 12)
                #endif
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    /// Cast & crew: resolve the query to a TMDB person (debounced), pull
    /// their film credits, keep the ones in the library. The server search
    /// only covers title/description/genre and list rows carry no cast.
    private func searchPeople(_ query: String) {
        personSearchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 3, TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey else {
            personMatchName = nil
            personMatches = []
            return
        }
        personSearchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            let people = await TMDBService.searchPeople(q, apiKey: apiKey)
            guard !Task.isCancelled, !people.isEmpty else {
                personMatchName = nil; personMatches = []
                return
            }
            // Each candidate's credits are matched with two indexed
            // catalog reads (strict tmdb id, then normalized title for rows
            // that carry no id). The old path built a dictionary over the
            // WHOLE library for every search, which a 350k catalog cannot do.
            var best: (name: String, hits: [VODDisplayItem])? = nil
            for person in people {
                guard !Task.isCancelled else { return }
                let credits = await TMDBService.personCredits(personID: person.id, isMovie: kind == .movie, apiKey: apiKey)
                guard !credits.isEmpty else { continue }
                let byTMDB = await vodStore.itemsByTMDBID(kind: kind, tmdbIDs: credits.map(\.id))
                let titles = credits.map { VODCatalogStore.normalized($0.title) }
                let byTitle = await vodStore.itemsByNormalizedTitle(kind: kind, titles: titles,
                                                                    requireNoTMDBID: true)
                var seen = Set<String>()
                var hits: [VODDisplayItem] = []
                for c in credits {
                    let hit = byTMDB[c.id] ?? byTitle[VODCatalogStore.normalized(c.title)]
                    guard let hit, seen.insert(hit.id).inserted else { continue }
                    hits.append(hit)
                }
                if hits.count > (best?.hits.count ?? 0) { best = (person.name, hits) }
            }
            guard !Task.isCancelled else { return }
            personMatchName = best?.name
            personMatches = best?.hits ?? []
        }
    }

    private func selectProvider(_ pid: Int?) {
        guard pid != selectedProviderID else { return }
        selectedProviderID = pid
        searchLibrary(searchText, providerID: pid)
    }

    /// Clears the search and collapses the field, landing on Search. The X clears everything that
    /// narrows the grid: the words, and a picked collection, studio or network.
    private func clearSearch() {
        searchCircleFocused = true
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.25)) {
                showSearchField = false
                searchText = ""
                clearPick()
                selectedProviderID = nil
                personMatchName = nil
                personMatches = []
            }
        }
    }

    /// Provider pills: one cached fetch per server (VODProviderNameCache),
    /// not one per body appearance. The Apple TV main-thread profile
    /// (2026-11-06 13:37:23) caught this resuming on the main actor with the
    /// SwiftData reads of effectiveUserAgent inside a 165 ms tab-switch
    /// turn; the model reads now happen once up front and the fetch plus map
    /// build run off the main actor. providerNames is written only when it
    /// changes (an equal @State write still re-renders every reader).
    private func loadProviderNames() async {
        guard let server = servers.first(where: { $0.isActive }) ?? servers.first,
              server.type == .dispatcharrAPI else {
            if !providerNames.isEmpty { providerNames = [:] }
            return
        }
        let request = VODProviderNameCache.Request(
            serverID: server.id.uuidString,
            baseURL: server.effectiveBaseURL,
            apiKey: server.effectiveApiKey,
            userAgent: server.effectiveUserAgent,
            authMode: server.dispatcharrHeaderMode)
        let map = await VODProviderNameCache.shared.names(for: request)
        if map != providerNames { providerNames = map }
    }

    private var pillSpacing: CGFloat {
        #if os(tvOS)
        return 12
        #else
        return 8
        #endif
    }

    @ViewBuilder
    private func genrePill(_ label: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        // Same capsule + focus treatment as the guide's group pills (the
        // shared TVCategoryPill draws the squared ring on focus).
        Button(action: action) {
            Text(label).scaledFont(.system(size: 22, weight: .medium))
        }
        .buttonStyle(MoviesPillStyle(isSelected: isSelected))
        #else
        MediaGenrePill(label: label, isSelected: isSelected, action: action)
        #endif
    }

    /// Horizontal poster rail (Recently Added).
    private func posterShelf(title: String, items: [VODDisplayItem]) -> some View {
        VStack(alignment: .leading, spacing: shelfTitleSpacing) {
            Text(title)
                .scaledFont(.headlineSmall)
                .foregroundColor(.textPrimary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: shelfCardSpacing) {
                    ForEach(items) { item in
                        gridPoster(item, width: shelfCardWidth)
                        #if os(tvOS)
                        .buttonStyle(MoviesPosterFocusStyle())
                        #else
                        .buttonStyle(.plain)
                        #endif
                        .contextMenu { gridMenu(item) }
                    }
                }
                .padding(.horizontal, 16)
                #if os(tvOS)
                .padding(.vertical, 20)
                #endif
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    #if os(tvOS)
    /// Continue Watching on TV: posters with how far in, opening Details on a click. Every play
    /// action says where it plays from once a server is set up (Android PlayLabels).
    private func continueShelf(_ pages: [MoviesHeroPage]) -> some View {
        let named = mediaSubTab != nil
        return VStack(alignment: .leading, spacing: shelfTitleSpacing) {
            Text("Continue Watching")
                .scaledFont(.headlineSmall)
                .foregroundColor(.textPrimary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: shelfCardSpacing) {
                    ForEach(pages) { page in
                        Button { heroDetails(page) } label: {
                            VODPosterCard(item: page.item, headers: page.artHeaders ?? dispatcharrHeaders,
                                          badge: searchBadge(page.item), progress: continueFraction(page))
                                .frame(width: shelfCardWidth)
                        }
                        .buttonStyle(MoviesPosterFocusStyle())
                        .contextMenu { continueMenu(page, named: named) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
        }
        .focusSection()
    }
    #endif

    /// How far into a Continue Watching page: this app's row, else the server's place.
    private func continueFraction(_ page: MoviesHeroPage) -> Double {
        if let p = page.progress, p.durationMs > 0 { return min(1, Double(p.positionMs) / Double(p.durationMs)) }
        if page.progress == nil, let e = page.plex { return e.progress }
        return 0
    }

    /// A Continue Watching page's long press: Details, Resume, Play from Beginning, the
    /// Watchlist and Remove.
    @ViewBuilder
    private func continueMenu(_ page: MoviesHeroPage, named: Bool) -> some View {
        Button { heroDetails(page) } label: { Label("Details", systemImage: "info.circle") }
        Button { heroPrimary(page) } label: {
            Label(ContinueLabels.play(server: page.serverName, resuming: page.hasProgress, named: named),
                  systemImage: "play.fill")
        }
        if page.hasProgress {
            Button { heroFromStart(page) } label: {
                Label(ContinueLabels.fromBeginning(server: page.serverName, named: named), systemImage: "gobackward")
            }
        }
        if !page.plexOnly {
            let saved = watchlistEntries.contains { $0.vodID == page.item.id
                && ($0.serverID == nil || $0.serverID == page.item.serverID.uuidString) }
            Button { WatchlistManager.toggle(page.item) } label: {
                Label(saved ? "Remove from Watchlist" : "Add to Watchlist",
                      systemImage: saved ? "bookmark.slash" : "bookmark")
            }
        }
        Button(role: .destructive) { heroRemove(page) } label: {
            Label("Remove from Continue Watching", systemImage: "trash")
        }
    }

    private var shelfTitleSpacing: CGFloat {
        #if os(tvOS)
        return 8
        #else
        return 8
        #endif
    }
    private var shelfCardSpacing: CGFloat {
        #if os(tvOS)
        return tvGridColumnSpacing
        #else
        // Android's EdgeToEdgePillRow: 8 between the cards.
        return 8
        #endif
    }
    private var shelfCardWidth: CGFloat {
        #if os(tvOS)
        // Match the grid's adaptive tile width (min 200, spacing 32) so
        // shelf posters line up with the library columns (Logan 2026-09-04).
        let w = geometryBox.gridWidth
        guard w > 0 else { return 200 }
        return (w - CGFloat(tvGridColumns - 1) * tvGridColumnSpacing) / CGFloat(tvGridColumns)
        #else
        // Android's Recommended for You row: 112 wide on a phone or tablet.
        return 112
        #endif
    }

    /// The library grid (also the search results grid).
    ///
    /// Generic over the collection so the same grid serves the search result
    /// array and `VODWindowList`, the catalog-backed library. The `ForEach`
    /// walks INDEXES, never the elements: an item-id identity would have to
    /// read every row in the catalog just to build the list, which is exactly
    /// what the windowed store exists to avoid. LazyVGrid only materializes
    /// the rows it draws, so only a window of titles is ever resident.
    private func posterGrid<C: RandomAccessCollection>(_ items: C) -> some View
    where C.Element == VODDisplayItem, C.Index == Int {
        LazyVGrid(columns: columns, spacing: gridRowSpacing) {
            ForEach(items.startIndex..<items.endIndex, id: \.self) { index in
                let item = items[index]
                gridPoster(item)
                #if os(tvOS)
                .buttonStyle(MoviesPosterFocusStyle())
                .focused($gridFocus, equals: item.id)
                #else
                .buttonStyle(.plain)
                #endif
                .contextMenu { gridMenu(item) }
                .id(VODWindowList.anchorID(index))
                .background(GeometryReader { g in
                    Color.clear.onAppear {
                        if index == items.startIndex {
                            geometryBox.rowPitch = g.size.height + gridRowSpacing
                        }
                    }
                })
            }
        }
        // Symmetric 18 pt margins so the posters sit centered (Logan
        // 2026-09-09); the alphabet rail overlays the right edge instead of
        // owning a gutter. Column gap 8 gives the two extra edge points.
        .padding(.vertical, 16)
        #if os(tvOS)
        // Last row's title and year must clear the bottom edge.
        .padding(.bottom, tvPosterGridBottomInset)
        #endif
        .padding(.horizontal, 18)
        .background(GeometryReader { g in
            Color.clear.onAppear { geometryBox.gridWidth = g.size.width - 36 }
                .onChange(of: g.size.width) { _, w in geometryBox.gridWidth = w - 36 }
        })
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Empty / Error
    @ViewBuilder
    private var emptyState: some View {
        if servers.isEmpty {
            EmptyStateView(
                icon: kindIcon,
                title: "No \(kindTitle)",
                message: "Add an Xtream Codes or Dispatcharr server to browse \(kindLower)."
            )
        } else if servers.first(where: { $0.isActive })?.supportsVOD == false {
            EmptyStateView(
                icon: kindIcon,
                title: "\(kindTitle) Unavailable",
                message: "M3U playlists do not include VOD content. Switch to an Xtream Codes or Dispatcharr API playlist in Settings > Playlists to browse \(kindLower)."
            )
        } else {
            EmptyStateView(
                icon: kindIcon,
                title: "No \(kindTitle)",
                message: serverContext("No \(kindLower) were returned by"),
                action: { refreshLibrary() },
                actionTitle: "Retry"
            )
        }
    }

    private func errorView(_ msg: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .scaledFont(.system(size: 40)).foregroundColor(.statusWarning)
            Text("Failed to load movies")
                .scaledFont(.headlineLarge).foregroundColor(.textPrimary)
            if let serverName = vodStore.lastMoviesServerName {
                Text("Server: \(serverName)")
                    .scaledFont(.labelMedium.subtext()).foregroundColor(Color.contrastText(.textSecondary))
            }
            Text(msg)
                .scaledFont(.bodyMedium.subtext()).foregroundColor(Color.contrastText(.textSecondary))
                .multilineTextAlignment(.center)
            PrimaryButton("Try Again") { refreshLibrary() }
                .frame(maxWidth: 200)
        }
        .padding(32)
    }

    private func serverContext(_ prefix: String) -> String {
        if let name = vodStore.lastMoviesServerName {
            return "\(prefix) \(name). Tap the retry button to try again."
        }
        return "Tap the retry button to try again."
    }
}

// MARK: - VOD Poster Card
struct VODPosterCard: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @Environment(\.aerioTextScale) private var textScale
    let item: VODDisplayItem
    var headers: [String: String] = [:]
    /// Where the title can be watched from, on every poster.
    var badge: String? = nil
    /// Continue Watching: how far in, drawn as a bar along the poster's foot (no rating then).
    var progress: Double? = nil
    /// TMDB art first when the cache has it (key set), provider poster
    /// otherwise. The card observes the cache so art lands as the
    /// background pass resolves titles.
    @ObservedObject private var art = TMDBArtCache.shared
    /// A stand-in for a title only Plex has: Plex's own art, loaded with Plex's headers.
    private var fromPlex: Bool { item.serverID == MoviesHeroPage.plexStandIn }
    private var posterURL: URL? { fromPlex ? item.posterURL : (art.posterURL(for: item) ?? item.posterURL) }
    /// TMDB first once matched, server otherwise (Logan 2026-11-03).
    private var cardRating: String { art.rating(for: item) ?? item.rating }
    private var cardYear: String { art.year(for: item) ?? item.releaseYear }

    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Poster image, uses authenticated fetch so Dispatcharr /media/ images load correctly
            // The 2:3 box is the SIZE ANCHOR and never changes: the image is
            // an overlay on it. With the image as the cell's only child, the
            // placeholder colour had no height until the art arrived and the
            // grid reflowed under the finger as posters loaded (Logan
            // 2026-09-09). Spinner only while there is no art URL at all; an
            // animating ProgressView under every poster invalidated layout.
            Rectangle()
                .fill(Color.cardBackground)
                .aspectRatio(2/3, contentMode: .fit)
                .overlay {
                    if fromPlex {
                        // Its own server's sign-in, whichever list drew the card.
                        MSRemoteImage(url: posterURL, headers: MediaServerManager.shared.serverImageHeaders(posterURL))
                    } else if posterURL != nil {
                        AuthPosterImage(url: posterURL, headers: headers)
                            .aspectRatio(2/3, contentMode: .fill)
                    } else {
                        ProgressView().tint(.textTertiary).scaleEffect(0.8)
                    }
                }
                .clipped()
            #if os(tvOS)
            // Fill the cell: a fixed 200x300 poster left every wider grid
            // cell as empty gap (Logan 2026-09-04, "too spread out").
            .aspectRatio(2/3, contentMode: .fit)
            .frame(maxWidth: .infinity)
            #endif
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.black.opacity(0.6))
                            Rectangle().fill(Color.accentPrimary)
                                .frame(width: g.size.width * min(1, progress))
                        }
                    }
                    #if os(tvOS)
                    .frame(height: 6)
                    #else
                    .frame(height: 3)
                    #endif
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            #if os(tvOS)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isFocused ? Color.accentPrimary : .clear, lineWidth: 2.5)
            )
            #endif
            .overlay(alignment: .topTrailing) {
                if let badge { MSBadge(note: badge) }
            }
            .overlay(alignment: .bottomTrailing) {
                if progress == nil, !cardRating.isEmpty {
                    #if os(tvOS)
                    // Readable from the couch (Logan 2026-09-05).
                    Text(cardRating)
                        .scaledFont(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.black.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(6)
                    #else
                    Text(cardRating)
                        .scaledFont(.system(size: 9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(Color.black.opacity(0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(4)
                    #endif
                }
            }

            // Text footer, fixed height so every card in the grid row is the same total
            // height regardless of title length or whether a year is present.
            // tvOS centres the title and year under the poster, like the
            // cast cards (Logan 2026-09-05); iOS keeps leading.
            VStack(alignment: textAlignment, spacing: 2) {
                // Title: reserves exactly 2-line height via a fixed frame so all cards
                // in the same grid row align regardless of actual title length.
                Text(item.displayName)
                    .scaledFont(.labelSmall)
                    .foregroundColor(.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(textAlignment == .center ? .center : .leading)
                    .frame(maxWidth: .infinity, alignment: textAlignment == .center ? .top : .topLeading)
                    #if os(tvOS)
                    .frame(height: TextScale.grow(44, textScale)) // 2 lines at labelSmall (18pt) on tvOS, grows with Text Size
                    #else
                    .frame(height: TextScale.grow(32, textScale)) // 2 lines at labelSmall on iOS, grows with Text Size
                    #endif

                // Year: always rendered (non-breaking space when absent) so every
                // card reserves the same vertical space for this line.
                Text(cardYear.isEmpty ? "\u{00A0}" : cardYear)
                    #if os(tvOS)
                    .scaledFont(.system(size: 16, weight: .medium).subtext())
                    .foregroundColor(cardYear.isEmpty ? .clear : Color.contrastText(.textSecondary))
                    #else
                    .scaledFont(.system(size: 10).subtext())
                    .foregroundColor(cardYear.isEmpty ? .clear : Color.contrastText(.textTertiary))
                    #endif
            }
            .padding(.bottom, 4)
        }
    }

    // Title and year centered under the poster on every platform (Logan
    // 2026-09-10; tvOS had it since 2026-09-05).
    private var textAlignment: HorizontalAlignment { .center }
}

// TVCategoryPill is defined in Components.swift

// MARK: - Movies tab redesign: sort order

enum MoviesSortOrder: String, CaseIterable {
    case titleAZ, titleZA, yearNewest, yearOldest, ratingHigh, recentlyAdded

    var label: String {
        switch self {
        case .titleAZ:       return "Title · A to Z"
        case .titleZA:       return "Title · Z to A"
        case .yearNewest:    return "Year · Newest"
        case .yearOldest:    return "Year · Oldest"
        case .ratingHigh:    return "Rating · Highest"
        case .recentlyAdded: return "Recently Added"
        }
    }
}

// MARK: - Movies tab redesign: hero

/// Continue Watching title at the top of the Movies tab: backdrop (poster
/// when the source has no backdrop), title, metadata line, plot, and the
/// action row.
/// One hero page: a title plus its resume row when it is in progress.
struct MoviesHeroPage: Identifiable {
    let item: VODDisplayItem
    let progress: WatchProgress?
    /// TMDB landscape art fetched by the owner when the row has none.
    var backdropOverride: URL? = nil
    /// A title the Plex server has partly watched (Android ServerContinue). `item` is then the
    /// playlist's copy when there is one, else a stand-in for the server's own title.
    var plex: PlexContinueEntry? = nil
    /// Image headers for a stand-in's server art; nil uses the playlist's.
    var artHeaders: [String: String]? = nil
    /// This app's row for the title, when `plex` took its place because it was watched there since.
    var olderHere: WatchProgress? = nil
    /// The server's entry for a title listed with this app's progress.
    var onServer: PlexContinueEntry? = nil
    var id: String { item.id }
    /// Whether the page is part way through, here or on the server.
    var hasProgress: Bool { progress != nil || plex != nil }
    /// The server's title with no playlist copy.
    var plexOnly: Bool { plex != nil && item.serverID == MoviesHeroPage.plexStandIn }
    /// Plays through Plex: a title only Plex has, and a show's episode, which is Plex's own.
    var playsOnPlex: Bool { plex != nil && (plexOnly || plex?.isShow == true) }
    /// The server it plays from; nil when it plays from the playlist.
    var serverName: String? { playsOnPlex ? plex?.serverName : nil }
    /// The serverID carried by stand-ins for the server's own titles.
    static let plexStandIn = UUID(uuidString: ServerOnlyMarks.standInServerID)!
}

/// Paged hero: one full-width MoviesHero per Continue Watching title. On
/// tvOS, focus moving right off a page's last button lands on the next
/// page's first button and the banner slides over; on iOS it swipes.
struct MoviesHeroCarousel: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let pages: [MoviesHeroPage]
    var headers: [String: String] = [:]
    /// Owner sets true to put focus on the aligned page's Resume; reset here.
    var focusRequest: Binding<Bool> = .constant(false)
    /// tvOS: Up from a hero button while the tab bar is hidden (page
    /// scrolled). The owner snaps to the top and shows the bar; the next
    /// Up then reaches the bar normally. The focus engine found the hidden
    /// bar from Resume but not from the other buttons (Logan 2026-09-03).
    /// tvOS: set true to put focus back on the hero button that held it
    /// last (falls back to Resume).
    var restoreRequest: Binding<Bool> = .constant(false)

    /// tvOS: true while any hero button has focus (owner shows the fixed
    /// tab-bar focus guide).
    var onHeroFocusChange: ((Bool) -> Void)? = nil
    let onPrimary: (MoviesHeroPage) -> Void
    let onPlayFromStart: (MoviesHeroPage) -> Void
    let onDetails: (MoviesHeroPage) -> Void
    let onRemove: (MoviesHeroPage) -> Void
    /// Long press on the primary button: Add to / Remove from Watchlist.
    var isOnWatchlist: ((MoviesHeroPage) -> Bool)? = nil
    var onToggleWatchlist: ((MoviesHeroPage) -> Void)? = nil

    /// tvOS: focus arriving from above is forwarded to the aligned page's
    /// Resume (geometry alone landed on the page peeking in on the right).
    /// The catcher exists only while focus is outside the hero, so Up from
    /// a hero button goes straight to the tab bar.
    @State private var currentID: String?

    /// Page the dots mark. While a hero button has focus that button's page
    /// wins: the scroll view nudges to keep a focused button visible, which
    /// can flip the view-aligned position id to the neighbour while the
    /// user is still on the same card (Logan 2026-09-05, Resume to Play
    /// from Beginning on page 2).
    private var activePageID: String? {
        #if os(tvOS)
        if let f = heroFocus, let page = pages.first(where: { f.hasPrefix($0.id + "|") }) {
            return page.id
        }
        #endif
        return currentID ?? pages.first?.id
    }
    #if os(tvOS)
    /// "<page id>|primary|start|details" of the focused hero button.
    @FocusState private var heroFocus: String?
    @FocusState private var catcherFocused: Bool
    /// Leading-edge catcher for Left from the aligned page's Resume: the
    /// previous page is entirely off screen, so the engine finds nothing
    /// (Logan 2026-09-08, DVR). Lands on the previous page's Details.
    @FocusState private var backCatcherFocused: Bool
    @State private var lastHeroButton: String?
    private var primaryFocusID: String { "\(currentID ?? pages.first?.id ?? "")|primary" }

    #endif

    var body: some View {
        VStack(spacing: 0) {
            #if os(tvOS)
            // Two different strips share the slot above the hero:
            // - no hero button focused: a SwiftUI catcher, so Down from the
            //   bar lands here and is forwarded to Resume;
            // - a hero button focused: a UIKit focus guide preferring the
            //   Movies tab pill, so Up from ANY hero button is redirected by
            //   the engine itself onto the pill. Device log 2026-09-04: the
            //   engine found the pill only from Resume, and
            //   requestFocusUpdate(to: pill) from a catcher never moved.
            // No hero button focused: a catcher so Down from the bar lands
            // here and is forwarded to Resume. While a hero button HAS
            // focus, the owner shows a fixed focus guide at the top of the
            // screen (outside the scroll content: in the scrolled state the
            // hero's top edge is above the screen, so anything placed here
            // is off screen and Up has no target; screenshots 2026-09-04).
            if heroFocus == nil {
                Color.clear
                    .frame(height: 8)
                    .frame(maxWidth: .infinity)
                    .focusable(true)
                    .focused($catcherFocused)
                    .onChange(of: catcherFocused) { _, focused in
                        guard focused else { return }
                        heroFocus = primaryFocusID
                    }
            } else {
                Color.clear.frame(height: 8)
            }
            #endif
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                cardStack
            } else {
                carousel
            }
            #else
            carousel
                .onChange(of: heroFocus) { _, id in
                    if id != nil { lastHeroButton = id }
                    onHeroFocusChange?(id != nil)
                    // Moving focus onto the next page's button reveals it
                    // without a paging scroll (the next card is already
                    // partly on screen), so the position id and the dots
                    // stayed on the old page (Logan 2026-09-05). Page the
                    // carousel to the focused card.
                    if let id, let page = pages.first(where: { id.hasPrefix($0.id + "|") }),
                       page.id != currentID {
                        withAnimation(.smooth(duration: 0.35)) { currentID = page.id }
                    }
                }
                .onChange(of: focusRequest.wrappedValue) { _, wanted in
                    guard wanted else { return }
                    heroFocus = primaryFocusID
                    focusRequest.wrappedValue = false
                }
                .onChange(of: restoreRequest.wrappedValue) { _, wanted in
                    guard wanted else { return }
                    // Only a button that still exists: a stale id is a
                    // silent no-op that leaves the top strip holding focus.
                    if let last = lastHeroButton, pages.contains(where: { last.hasPrefix($0.id + "|") }) {
                        heroFocus = last
                    } else {
                        heroFocus = primaryFocusID
                    }
                    restoreRequest.wrappedValue = false
                }
                #endif
        }
    }

    #if os(iOS)
    /// Phone hero: the shared card deck (Logan's wife, 2026-09-05); same
    /// pages and actions as the carousel.
    private var cardStack: some View {
        PhoneCardDeck(items: pages, cardHeight: heroHeight,
                      onCurrentChange: { currentID = $0.id }) { page in
            MoviesHero(
                item: page.item,
                progress: page.progress,
                backdropOverride: page.backdropOverride,
                headers: page.artHeaders ?? headers,
                plex: page.plex,
                onPrimary: { onPrimary(page) },
                onPlayFromStart: { onPlayFromStart(page) },
                onDetails: { onDetails(page) },
                onRemove: page.hasProgress ? { onRemove(page) } : nil,
                isOnWatchlist: isOnWatchlist?(page) ?? false,
                onToggleWatchlist: onToggleWatchlist.map { toggle in { toggle(page) } },
                primaryFocusID: page.id
            )
        }
    }
    #endif

    @ViewBuilder
    private func heroPage(_ page: MoviesHeroPage, width: CGFloat) -> some View {
        MoviesHero(
            item: page.item,
            progress: page.progress,
            backdropOverride: page.backdropOverride,
            headers: page.artHeaders ?? headers,
            plex: page.plex,
            onPrimary: { onPrimary(page) },
            onPlayFromStart: { onPlayFromStart(page) },
            onDetails: { onDetails(page) },
            onRemove: page.hasProgress ? { onRemove(page) } : nil,
            isOnWatchlist: isOnWatchlist?(page) ?? false,
            onToggleWatchlist: onToggleWatchlist.map { toggle in { toggle(page) } },
            primaryFocusID: page.id
        )
        .frame(width: width)
        .id(page.id)
    }

    /// Page dots centred just beneath the carousel (Logan 2026-09-05),
    /// hung off the bottom edge so the hero's height is unchanged.
    @ViewBuilder
    private var dots: some View {
        if pages.count > 1 {
            HStack(spacing: 8) {
                ForEach(pages) { page in
                    Circle()
                        .fill(page.id == activePageID
                              ? Color.accentPrimary : Color.textTertiary.opacity(0.5))
                        .frame(width: dot, height: dot)
                }
            }
            .offset(y: dotInset)
        }
    }

    private var carousel: some View {
        GeometryReader { geo in
            // Pages are narrower than the row so the next title peeks in
            // (Logan 2026-09-03). Single page keeps the full width.
            let pageWidth = pages.count > 1 ? geo.size.width * pageFraction : geo.size.width
            #if os(tvOS)
            // No ScrollView on tvOS. The focus engine scrolls any scroll
            // view to keep the focused button visible, and it fought the
            // page change: the paging animation stopped as soon as the
            // next card's Resume was on screen (x=350 of 1019), the
            // view-aligned tracker still called card 1 the aligned page,
            // and the first focus move after that (Details) made the
            // scroll view rewrite the position id back to card 1 and snap
            // (device log 2026-09-08 18:45). A plain HStack offset by the
            // page index has exactly one mover: the focus handler.
            let index = pages.firstIndex(where: { $0.id == currentID }) ?? 0
            HStack(spacing: pageSpacing) {
                ForEach(pages) { page in heroPage(page, width: pageWidth) }
            }
            .offset(x: -CGFloat(index) * (pageWidth + pageSpacing))
            .animation(.smooth(duration: 0.35), value: index)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .overlay(alignment: .leading) {
                if index > 0 {
                    Color.clear
                        .frame(width: 8)
                        .frame(maxHeight: .infinity)
                        .focusable(true)
                        .focused($backCatcherFocused)
                        .onChange(of: backCatcherFocused) { _, focused in
                            guard focused, index > 0 else { return }
                            heroFocus = "\(pages[index - 1].id)|details"
                        }
                }
            }
            .focusedHeroPage($heroFocus)
            .onChange(of: currentID) { old, new in
                debugLog("[HERO] page \(pageLabel(old)) -> \(pageLabel(new)) (focus \(heroFocus ?? "nil"))")
            }
            .overlay(alignment: .bottom) { dots }
            #else
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: pageSpacing) {
                    ForEach(pages) { page in heroPage(page, width: pageWidth) }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $currentID)
            .scrollClipDisabled()
            .overlay(alignment: .bottom) { dots }
            #endif
        }
        .frame(height: heroHeight)
        #if os(iOS)
        // Room for the dots hung below the card; without it they sat on
        // the next section's header (screenshot 2026-09-05 16:27).
        .padding(.bottom, 24)
        #endif
    }

    #if os(tvOS)
    private let heroHeight: CGFloat = 420
    private let dot: CGFloat = 10
    /// Distance the dots hang below the carousel's bottom edge.
    private let dotInset: CGFloat = 22
    private let pageFraction: CGFloat = 0.62
    #if os(tvOS)
    private func pageLabel(_ id: String?) -> String {
        guard let id, let i = pages.firstIndex(where: { $0.id == id }) else { return "nil" }
        return "page\(i + 1)"
    }
    #endif
    private let pageSpacing: CGFloat = 8
    #else
    private let heroHeight: CGFloat = 220
    private let dot: CGFloat = 6
    private let dotInset: CGFloat = 28
    /// Narrower page so the next title peeks in (Logan 2026-09-05).
    private let pageFraction: CGFloat = 0.78
    private let pageSpacing: CGFloat = 8
    #endif
}

struct MoviesHero: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    /// Settings > Appearance > Text Size: the hero keeps its fixed height
    /// (focus and scroll thresholds depend on it), so copy sheds lines instead.
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.aerioSubtextScale) private var subtextScale
    let item: VODDisplayItem
    let progress: WatchProgress?
    var backdropOverride: URL? = nil
    var headers: [String: String] = [:]
    /// The Plex server's place in the title, for a page without a progress row of its own.
    var plex: PlexContinueEntry? = nil
    /// TMDB synopsis first when cached (Logan 2026-09-04: the provider's
    /// plot arrived in Polish), provider plot otherwise.
    @ObservedObject private var art = TMDBArtCache.shared
    let onPrimary: () -> Void
    let onPlayFromStart: () -> Void
    let onDetails: () -> Void
    /// Long press on Resume: Remove from Continue Watching. nil when the
    /// page is not a resume row.
    var onRemove: (() -> Void)? = nil
    var isOnWatchlist: Bool = false
    var onToggleWatchlist: (() -> Void)? = nil
    /// The hero menu behind the right-most options circle (Logan 2026-09-10, all platforms).
    @State private var showOptions = false
    /// Pixel size of the loaded hero art; nil until it lands. Decides
    /// whether the art fills the wide slot or gets a poster-shaped one.
    @State private var artPixelSize: CGSize? = nil
    /// tvOS: base id the carousel uses to focus this page's buttons
    /// ("<id>|primary", "<id>|start", "<id>|details").
    var primaryFocusID: String? = nil
    #if os(tvOS)
    @Environment(\.heroFocusBinding) private var heroFocusBinding
    #endif

    /// TMDB first once matched, server otherwise (Logan 2026-11-03).
    private var heroYear: String { art.year(for: item) ?? item.releaseYear }
    private var heroRating: String { art.rating(for: item) ?? item.rating }
    private var heroGenre: String { art.genres(for: item) ?? item.genreText }

    private var metaParts: [String] {
        var parts: [String] = []
        if !heroYear.isEmpty { parts.append(heroYear) }
        // Episode rows lead with where the viewer is in the show.
        if let p = progress, p.seasonNumber > 0 {
            parts.append("S\(p.seasonNumber) E\(p.episodeNumber)")
        } else if progress == nil, let e = plex, e.isShow, let season = e.item.season, let episode = e.item.episode {
            parts.append("S\(season) E\(episode)")
        }
        let d = item.durationText
        if !d.isEmpty { parts.append(d) }
        if let g = heroGenre.components(separatedBy: ",").first?
            .trimmingCharacters(in: .whitespaces), !g.isEmpty { parts.append(g) }
        return parts
    }

    /// Position and length in ms: this app's row first, the server's otherwise.
    private var place: (position: Int64, duration: Int64)? {
        if let p = progress { return (Int64(p.positionMs), Int64(p.durationMs)) }
        if let e = plex { return (e.item.viewOffsetMs, e.item.durationMs) }
        return nil
    }

    private var hasProgress: Bool { progress != nil || plex != nil }

    private var remainingLabel: String? {
        guard let p = place, p.duration > 0 else { return nil }
        let leftMin = max(0, Int((p.duration - p.position) / 60_000))
        if leftMin >= 60 { return "\(leftMin / 60) h \(leftMin % 60) min left" }
        return "\(leftMin) min left"
    }

    private var fraction: Double {
        guard let p = place, p.duration > 0 else { return 0 }
        return Double(p.position) / Double(p.duration)
    }

    /// TMDB art first when a key is set, then the provider's (Logan
    /// 2026-09-04), then the poster.
    private var artworkURL: URL? { backdropOverride ?? item.backdropURL ?? item.posterURL }

    /// A stand-in for a title only Plex has: its poster comes from Plex with Plex's headers.
    private var fromPlex: Bool { item.serverID == MoviesHeroPage.plexStandIn }

    #if os(tvOS)
    private let heroHeight: CGFloat = 420
    private let corner: CGFloat = 24
    #else
    private let heroHeight: CGFloat = 220
    private let corner: CGFloat = 16
    #endif

    var body: some View {
        #if os(tvOS)
        // Full bleed on TV: the art fades into the page background on the
        // left and bottom, so there is no card edge to see (Logan
        // 2026-09-03: a clipped card showed a faint boundary).
        // Only the ART is clipped to the rounded shape; the fades and copy
        // are drawn unclipped over it. Clipping the whole stack rasterized
        // it as its own layer and left a faint seam along the corner even
        // where the fade matched the page background (Logan 2026-09-03).
        // The fades are alpha MASKS on the art, not page-coloured paint over
        // it. Painted fades were invisible only at full opacity on this
        // page; during a tab switch the incoming tab composites at partial
        // alpha and the painted rectangle showed as a lighter hard-edged box
        // for ~0.5 s (recording 2026-09-05 01:07, "left edge flickering").
        ZStack(alignment: .leading) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                // A fitted portrait poster is drawn whole, unfaded
                // (Android parity); the fades are for wide backdrops.
                .mask(portraitArtWidth == nil ? AnyView(leadingFadeMask) : AnyView(Color.white))
                .mask(portraitArtWidth == nil ? AnyView(bottomFadeMask) : AnyView(Color.white))
            copy
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        #else
        ZStack(alignment: .leading) {
            // Opaque base: portrait art sits at the trailing edge and the
            // placeholder is clear, so without it the card behind in the
            // phone deck showed its title and buttons through this one.
            Color.appBackground
            artwork
            // Android parity (MediaHeroCard): the scrim stops at a portrait
            // poster's slot so the fitted poster is drawn clean.
            gradient
                .padding(.trailing, portraitArtWidth ?? 0)
            copy
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        // Tapping the artwork opens Details, same as the Info button
        // (Logan 2026-11-03, Android parity); the buttons in the copy
        // column take their own taps first, so Resume still plays.
        .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .onTapGesture(perform: onDetails)
        // On the phone the card deck places the card (its front edge lines
        // up with the library grid, Logan 2026-09-09); iPad's carousel keeps
        // the 16 pt inset.
        .padding(.horizontal, UIDevice.current.userInterfaceIdiom == .phone ? 0 : 16)
        #endif
    }

    /// The hero art slot.
    ///
    /// A LANDSCAPE image (a real backdrop) fills the full-width slot: aspect
    /// fill scales it to the hero's height and only the sides are trimmed.
    /// A PORTRAIT image (the poster fallback, used when neither TMDB nor the
    /// provider has a backdrop) used to go through the same aspect fill,
    /// which blew a 2:3 poster up to the hero's WIDTH and cropped away
    /// everything but a band across the middle (Logan 2026-09-14: "a huge
    /// crop showing only torsos"). Portrait art now keeps the hero's HEIGHT,
    /// takes its width from its own aspect and sits at the trailing edge,
    /// drawn whole, with the copy column beside it (same treatment as the
    /// Live TV preview banner, b2fc738).
    @ViewBuilder
    private var artwork: some View {
        GeometryReader { geo in
            if fromPlex, let width = portraitArtWidth {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    MSRemoteImage(url: artworkURL, headers: headers)
                        .frame(width: width, height: geo.size.height)
                        .clipped()
                }
                .frame(width: geo.size.width, height: geo.size.height)
            } else if let url = artworkURL {
                let image = AuthPosterImage(url: url,
                                            headers: headers,
                                            onImageLoaded: { size in
                                                if artPixelSize != size { artPixelSize = size }
                                            },
                                            placeholder: .clear,
                                            maxPixel: 1920)
                    .id(url)
                if let width = portraitArtWidth {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        image
                            .aspectRatio(contentMode: .fit)
                            .frame(width: width, height: geo.size.height)
                            .clipped()
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    image
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            } else {
                Color.clear
            }
        }
    }

    /// Width of the poster-shaped slot when the loaded art is portrait;
    /// nil for landscape art, which keeps the full-width
    /// slot. Unknown until the bitmap lands, so the first pass draws the
    /// landscape slot and swaps once measured.
    private var portraitArtWidth: CGFloat? {
        if fromPlex { return (heroHeight * 2 / 3).rounded() }
        guard let s = artPixelSize, s.width > 0, s.height > 0 else { return nil }
        let ratio = s.width / s.height
        // Only TRUE portrait (under 0.8, same cutoff as the Live TV preview
        // banner) gets the poster slot; near-square art keeps the fill slot.
        guard ratio < GuidePreviewPortraitArt.maxAspect else { return nil }
        return max(80, (heroHeight * ratio).rounded())
    }

    #if os(tvOS)
    /// Inverse of the old painted gradient: fully transparent through the
    /// leading band so the rounded corners never show an edge.
    private var leadingFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .white.opacity(0), location: 0),
                .init(color: .white.opacity(0), location: 0.12),
                .init(color: .white.opacity(0.08), location: 0.38),
                .init(color: .white.opacity(0.65), location: 0.7),
                .init(color: .white.opacity(0.95), location: 1)
            ],
            startPoint: .leading, endPoint: .trailing)
    }

    private var bottomFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .white, location: 0.55),
                .init(color: .white.opacity(0), location: 1)
            ],
            startPoint: .top, endPoint: .bottom)
    }
    #endif

    private var gradient: some View {
        #if os(tvOS)
        EmptyView()
        #else
        LinearGradient(
            stops: [
                .init(color: Color.appBackground.opacity(0.05), location: 0),
                .init(color: Color.appBackground.opacity(0.92), location: 1)
            ],
            startPoint: .top, endPoint: .bottom)
        #endif
    }

    private var copy: some View {
        VStack(alignment: .leading, spacing: copySpacing) {
            // No eyebrow (Logan 2026-09-03): the carousel is Continue
            // Watching, the label was redundant.
            Text(item.displayName)
                .scaledFont(titleFont)
                .foregroundColor(.textPrimary)
                .lineLimit(textScale > 1.1 ? 1 : 2)
            if !metaParts.isEmpty || !heroRating.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(metaParts.enumerated()), id: \.offset) { idx, part in
                        if idx > 0 { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                        Text(part)
                    }
                    if !heroRating.isEmpty {
                        if !metaParts.isEmpty { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill").scaledFont(.system(size: metaSize - 4))
                            Text(heroRating)
                        }
                        .foregroundColor(.accentPrimary)
                    }
                }
                .scaledFont(.system(size: metaSize, weight: .medium).subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
                #if os(iOS)
                // One line on the phone card; a long genre list wrapped to three.
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                #endif
            }
            #if os(tvOS)
            if case let plot = (art.overview(for: item) ?? item.plotText), !plot.isEmpty {
                Text(plot)
                    .scaledFont(.bodySmall.subtext())
                    .foregroundColor(Color.contrastText(.textPrimary.opacity(0.85)))
                    .lineLimit(textScale * subtextScale > 1.25 ? 1 : (textScale * subtextScale > 1.0 ? 2 : 3))
                    .frame(maxWidth: 560, alignment: .leading)
            }
            #endif
            actions
        }
        .padding(copyInset)
        // A portrait poster owns the trailing edge of the slot: the copy
        // column stops short of it instead of running underneath.
        .padding(.trailing, portraitArtWidth ?? 0)
        #if os(tvOS)
        .frame(maxWidth: 720, alignment: .leading)
        #else
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    /// Hide / Unhide sits in the options menu too (Android parity); a stand-in for a title only
    /// Plex has is not the playlist's to hide.
    private var hideable: Bool { item.serverID != MoviesHeroPage.plexStandIn }
    private var hasOptions: Bool { onToggleWatchlist != nil || onRemove != nil || hideable }

    private var actions: some View {
        HStack(spacing: 12) {
            primaryButton
            #if os(tvOS)
            if hasProgress {
                heroFocusable(MoviesHeroButton(title: "Play from Beginning", systemImage: "gobackward",
                                               isPrimary: false, action: onPlayFromStart), role: "start")
            }
            heroFocusable(MoviesHeroButton(title: "Details", systemImage: "info.circle",
                                           isPrimary: false, action: onDetails), role: "details")
            if hasOptions {
                // A 60 pt circle like the nav bar's Refresh and Search, in
                // the hero pill colours (Logan 2026-09-10).
                heroFocusable(MoviesHeroButton(title: "", systemImage: "ellipsis",
                                               isPrimary: false, action: { showOptions = true }), role: "options")
            }
            #else
            if hasProgress {
                MoviesHeroButton(title: "", systemImage: "gobackward",
                                 isPrimary: false, action: onPlayFromStart)
            }
            MoviesHeroButton(title: "", systemImage: "info.circle",
                             isPrimary: false, action: onDetails)
            if hasOptions {
                MoviesHeroButton(title: "", systemImage: "ellipsis",
                                 isPrimary: false, action: { showOptions = true })
            }
            if let remainingLabel {
                Text(remainingLabel)
                    .scaledFont(.labelSmall.subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
            }
            #endif
        }
        .padding(.top, 4)
        // The menu that used to sit behind a long press on Resume.
        .confirmationDialog("Options", isPresented: $showOptions, titleVisibility: .hidden) {
            if let onToggleWatchlist {
                Button(action: onToggleWatchlist) {
                    Label(isOnWatchlist ? "Remove from Watchlist" : "Add to Watchlist",
                          systemImage: isOnWatchlist ? "bookmark.slash" : "bookmark")
                }
            }
            if hideable { HiddenVODStore.menuButton(item) }
            if let onRemove {
                Button(role: .destructive, action: onRemove) {
                    Label("Remove from Continue Watching", systemImage: "trash")
                }
            }
        }
        #if os(tvOS)
        // One focus section for the row: Up from ANY button is resolved
        // from the row's frame, the frame Resume already reaches the
        // (system-collapsed) tab bar from (Logan 2026-09-03: Up from Play
        // from Beginning went nowhere at that scroll position).
        .focusSection()
        #endif
    }

    @ViewBuilder
    private var primaryButton: some View {
        heroFocusable(MoviesHeroButton(
            title: hasProgress ? "Resume" : "Play",
            systemImage: "play.fill", isPrimary: true, action: onPrimary), role: "primary")
    }

    /// tvOS: binds a hero button to the carousel's focus state under
    /// "<page id>|<role>" so the carousel knows when ANY hero button has
    /// focus (its Up catcher must not exist then; tracking only Resume
    /// left Up from Details bouncing back to Resume, Logan 2026-09-03).
    @ViewBuilder
    private func heroFocusable<V: View>(_ view: V, role: String) -> some View {
        #if os(tvOS)
        if let binding = heroFocusBinding, let primaryFocusID {
            view.focused(binding, equals: "\(primaryFocusID)|\(role)")
        } else {
            view
        }
        #else
        view
        #endif
    }

    #if os(tvOS)
    private let copySpacing: CGFloat = 12
    private let copyInset: CGFloat = 44
    private let eyebrowSize: CGFloat = 16
    private let metaSize: CGFloat = 20
    private var titleFont: AerioFont { .displayLarge }
    #else
    private let copySpacing: CGFloat = 6
    private let copyInset: CGFloat = 16
    private let eyebrowSize: CGFloat = 11
    private let metaSize: CGFloat = 13
    private var titleFont: AerioFont { .displayMedium }
    #endif
}

/// Hero action: accent-filled primary, elevated secondary. tvOS focus is a
/// white ring on the primary (an accent ring would vanish on the accent
/// fill) and the usual accent ring on secondaries.
struct MoviesHeroButton: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let title: String
    let systemImage: String
    let isPrimary: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .scaledFont(.system(size: iconSize, weight: .semibold))
                if !title.isEmpty {
                    Text(title)
                        .scaledFont(.system(size: textSize, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundColor(isPrimary ? .appBackground : .textPrimary)
            .padding(.horizontal, title.isEmpty ? 0 : hPad)
            .frame(width: title.isEmpty ? height : nil, height: height)
            // Pills, like the rest of the app (Logan 2026-09-05).
            .background(
                Capsule()
                    .fill(isPrimary ? Color.accentPrimary : Color.elevatedBackground)
            )
        }
        .buttonStyle(MoviesHeroButtonStyle(isPrimary: isPrimary))
    }

    #if os(tvOS)
    private let iconSize: CGFloat = 22
    private let textSize: CGFloat = 22
    private let hPad: CGFloat = 26
    private let height: CGFloat = 60
    #else
    private let iconSize: CGFloat = 15
    private let textSize: CGFloat = 15
    private let hPad: CGFloat = 18
    private let height: CGFloat = 40
    #endif
}

private struct MoviesHeroButtonStyle: ButtonStyle {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let isPrimary: Bool
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        configuration.label
            .overlay(
                Capsule()
                    .stroke(isPrimary ? Color.white : Color.accentPrimary,
                            lineWidth: isFocused ? 3 : 0)
            )
            .scaleEffect(isFocused ? 1.04 : 1.0)
            .opacity(configuration.isPressed ? 0.7 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
        #else
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1.0)
        #endif
    }
}

// MARK: - Filter page (Providers + Groups)

#if os(tvOS)
/// Full-screen Filter for the Movies tab: tab column on the left
/// (Providers only for Dispatcharr Direct Connect, where the account list
/// is known), toggle rows on the right, Done below. Groups listed are the
/// ones on enabled providers; switching a provider off hides its groups
/// from the library too (see MoviesView.effectiveHiddenGroups).
struct MoviesFilterPage: View {
    let providerNames: [Int: String]
    @Binding var disabledProviders: Set<String>
    let groups: [String]
    @Binding var hiddenGroups: Set<String>
    /// "Hidden" row: offered only when this playlist has hidden titles of
    /// this kind, unchecked by default, and the FIRST row in the list.
    var hiddenCategoryAvailable: Bool = false
    var hiddenCategoryOn: Bool = false
    var onToggleHiddenCategory: (() -> Void)? = nil
    let onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    private enum Tab: String, CaseIterable { case providers = "Providers", groups = "Groups" }
    @State private var tab: Tab = .groups

    private var hasProviders: Bool { providerNames.count >= 2 }
    private var visibleRowCount: Int {
        if tab == .providers && hasProviders { return providerNames.count }
        return groups.count + (hiddenGroups.isEmpty ? 0 : 1) + (hiddenCategoryAvailable ? 1 : 0)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 18) {
                Text("Filter")
                    .scaledFont(.system(size: 31, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .padding(.top, 6)
                if hasProviders {
                    HStack(spacing: 10) {
                        ForEach(Tab.allCases, id: \.self) { t in
                            Button { tab = t } label: {
                                Text(t.rawValue)
                                    .scaledFont(.system(size: 24, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(NativeSheetRowStyle(isSelected: tab == t))
                        }
                    }
                    .focusSection()
                }
                ScrollView {
                    VStack(spacing: 12) {
                        if tab == .providers && hasProviders {
                            ForEach(providerNames.keys.sorted(), id: \.self) { pid in
                                let on = !disabledProviders.contains(String(pid))
                                filterRow(providerNames[pid] ?? "Provider \(pid)", on: on) {
                                    if on {
                                        // Keep at least one provider on.
                                        guard disabledProviders.count < providerNames.count - 1 else { return }
                                        disabledProviders.insert(String(pid))
                                    } else {
                                        disabledProviders.remove(String(pid))
                                    }
                                    onChange()
                                }
                            }
                        } else {
                            if hiddenCategoryAvailable {
                                filterRow("Hidden", on: hiddenCategoryOn) {
                                    onToggleHiddenCategory?()
                                }
                            }
                            if !hiddenGroups.isEmpty {
                                filterRow("Show All Groups", on: false, accent: true) {
                                    hiddenGroups.removeAll()
                                    onChange()
                                }
                            }
                            ForEach(groups, id: \.self) { name in
                                let on = !hiddenGroups.contains(name)
                                filterRow(name, on: on) {
                                    if on { hiddenGroups.insert(name) } else { hiddenGroups.remove(name) }
                                    onChange()
                                }
                            }
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 6)
                }
                .focusSection()
                // Hug the rows (a fixed height left a blank band under a
                // short list); cap so long group lists scroll.
                .frame(height: min(720, CGFloat(visibleRowCount) * 78 + 24))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 22)
            .frame(width: 470)
            .glassPanel()
        }
        .onAppear { tab = hasProviders ? .providers : .groups }
        .onExitCommand { dismiss() }
    }

    /// Native action-sheet row: centred label, check suffix when on.
    private func filterRow(_ title: String, on: Bool, accent: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(on && !accent ? "\(title)  \u{2713}" : title)
                .scaledFont(.system(size: 26, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(NativeSheetRowStyle(isSelected: false))
    }
}
#endif

/// tvOS action-sheet row look: translucent capsule at rest, white with
/// accent text when focused; a selected tab is accent-filled.
private struct NativeSheetRowStyle: ButtonStyle {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let isSelected: Bool
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(isFocused ? .accentPrimary : (isSelected ? .appBackground : .accentPrimary))
            .padding(.horizontal, 22)
            .frame(minHeight: 66)
            .background(
                Capsule().fill(isFocused ? Color.white
                               : (isSelected ? Color.accentPrimary : Color.white.opacity(0.10)))
            )
            .scaleEffect(isFocused ? 1.03 : 1.0)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}

private extension View {
    /// Liquid Glass panel on tvOS 26+, material fallback before that.
    @ViewBuilder
    func glassPanel() -> some View {
        if #available(iOS 26, tvOS 26, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: 36))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        }
    }
}

// MARK: - Movies tab redesign: alphabet rail

/// # then A to Z down the leading edge. Letters with no titles are dimmed
/// and inert. On tvOS a letter jumps as soon as it takes focus (and on
/// click); on iOS a tap jumps.
struct AlphabetRail: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let available: Set<String>
    /// Set by the owner to move focus onto a letter (tvOS); cleared here.
    var focusRequest: Binding<String?> = .constant(nil)
    var onFocusChange: ((Bool) -> Void)? = nil
    /// tvOS: Right on a letter leaves the rail (the owner puts focus back
    /// on the grid). Moves are handled here because the focus engine did
    /// not cross between the rail and the scroll content on its own.
    var onExitRight: (() -> Void)? = nil
    /// tvOS: Up from # leaves the rail upward (owner focuses the hero).
    var onExitUp: (() -> Void)? = nil
    let onSelect: (String) -> Void

    nonisolated static let letters: [String] = ["#"] + (65...90).map { String(UnicodeScalar($0)!) }

    /// Full column height (27 cells), for centering the parked rail.
    static var totalHeight: CGFloat {
        #if os(tvOS)
        return 27 * 32
        #else
        return 27 * 21
        #endif
    }

    /// Rail bucket for a title: its first letter, folded to A to Z, or #
    /// for anything else (digits, symbols, leading articles kept as-is).
    nonisolated static func bucket(for name: String) -> String {
        guard let first = stripQualityPrefix(name).first else { return "#" }
        let folded = String(first).folding(options: .diacriticInsensitive, locale: nil).uppercased()
        guard let c = folded.first, c.isLetter, c.isASCII else { return "#" }
        return String(c)
    }

    /// Provider quality tags in front of the real title ("4K: Thor",
    /// "[HD] Alien", "UHD - Dune", "FHD | Heat") are dropped so the rail
    /// buckets on the title itself (Logan 2026-09-03).
    nonisolated static func stripQualityPrefix(_ name: String) -> Substring {
        var s = Substring(name.trimmingCharacters(in: .whitespaces))
        while true {
            var t = s
            if t.first == "[" || t.first == "(" { t = t.dropFirst() }
            guard let tag = ["UHD", "FHD", "4K", "HD", "SD"].first(where: {
                t.uppercased().hasPrefix($0)
            }) else { break }
            t = t.dropFirst(tag.count)
            if t.first == "]" || t.first == ")" { t = t.dropFirst() }
            // Require a separator (or space) after the tag so "Hidden" is
            // not mistaken for an HD tag.
            guard let sep = t.first, sep == ":" || sep == "-" || sep == "|" || sep == " " else { break }
            while let c = t.first, c == ":" || c == "-" || c == "|" || c == " " { t = t.dropFirst() }
            guard !t.isEmpty, t != s else { break }
            s = t
        }
        return s
    }

    #if os(tvOS)
    @FocusState private var focused: String?
    #endif

    #if os(iOS)
    /// Letter under the last touch, so a slide only fires on a change.
    @State private var touchedLetter: String?
    #endif

    var body: some View {
        #if os(iOS)
        // Phone: the whole column is one touch surface, like the Contacts
        // index. Tap or slide anywhere across the rail's width and the
        // letter at that height is chosen; a per-letter Button left the
        // gaps and the lane beside the glyphs to the poster grid beneath
        // (Logan 2026-09-05, "tapped M and ended up in a movie").
        VStack(spacing: spacing) {
            ForEach(Self.letters, id: \.self) { letter in
                Text(letter)
                    .font(.system(size: fontSize, weight: .semibold, design: .rounded))  // index rail: fixed-height control, not scaled
                    .foregroundColor(letterColor(letter, enabled: available.contains(letter)))
                    .frame(width: cell, height: cell)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { choose(at: $0.location.y) }
                .onEnded { _ in touchedLetter = nil }
        )
        #else
        VStack(spacing: spacing) {
            ForEach(Self.letters, id: \.self) { letter in
                let enabled = available.contains(letter)
                Button {
                    let target = nearestAvailable(to: letter)
                    debugLog("[RAIL] tap \(letter) -> \(target ?? "none")")
                    if let target { onSelect(target) }
                } label: {
                    Text(letter)
                        .font(.system(size: fontSize, weight: .semibold, design: .rounded))  // index rail: fixed-height control, not scaled
                        .foregroundColor(letterColor(letter, enabled: enabled))
                        .frame(width: cell, height: cell)
                        #if os(tvOS)
                        .background(
                            Circle().fill(focused == letter ? Color.accentPrimary.opacity(0.25) : .clear)
                        )
                        .overlay(
                            Circle().stroke(Color.white, lineWidth: focused == letter ? 2 : 0)
                        )
                        #endif
                }
                // App-owned focus visual (the circle above); the system
                // platter .plain draws on tvOS is the big white pill.
                #if os(tvOS)
                .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
                #else
                .buttonStyle(.plain)
                #endif
                // Every letter stays focusable (Logan 2026-09-03: on a panel
                // where most titles start with a digit, only # was enabled
                // and the rail could not take focus). Unavailable letters
                // are dimmed and resolve to the nearest one with titles.
                #if os(tvOS)
                .focused($focused, equals: letter)
                #endif
            }
        }
        .padding(.leading, leadingInset)
        #if os(tvOS)
        .focusSection()
        .onChange(of: focused) { old, letter in
            onFocusChange?(letter != nil)
            // Entering from outside lands on # (Logan 2026-09-03); moving
            // within the rail is left alone. Focus alone never moves the
            // grid; only a click does.
            if old == nil, let letter, letter != "#" {
                focused = "#"
            }
        }
        .onChange(of: focusRequest.wrappedValue) { _, letter in
            guard let letter else { return }
            focused = letter
            focusRequest.wrappedValue = nil
        }
        // Only Right is handled; the focus engine steps letters on its own
        // (handling Up/Down here too moved two letters per swipe).
        .onMoveCommand { direction in
            switch direction {
            case .right: onExitRight?()
            case .up: if focused == Self.letters.first { onExitUp?() }
            default: break
            }
        }
        #endif
        #endif
    }

    #if os(iOS)
    private func choose(at y: CGFloat) {
        let pitch = cell + spacing
        let index = min(Self.letters.count - 1, max(0, Int(y / pitch)))
        let letter = Self.letters[index]
        guard letter != touchedLetter else { return }
        touchedLetter = letter
        let target = nearestAvailable(to: letter)
        debugLog("[RAIL] touch \(letter) -> \(target ?? "none")")
        if let target { onSelect(target) }
    }
    #endif

    /// The letter itself when it has titles, else the closest one after
    /// it, else the closest one before it.
    private func nearestAvailable(to letter: String) -> String? {
        if available.contains(letter) { return letter }
        guard let idx = Self.letters.firstIndex(of: letter) else { return nil }
        if let after = Self.letters[idx...].first(where: { available.contains($0) }) { return after }
        return Self.letters[..<idx].last(where: { available.contains($0) })
    }

    private func letterColor(_ letter: String, enabled: Bool) -> Color {
        #if os(tvOS)
        if focused == letter { return .white }
        #endif
        return enabled ? .textSecondary : .textTertiary.opacity(0.35)
    }

    // Condensed (Logan 2026-09-03): 27 cells at these sizes run ~700pt on
    // TV and ~400pt on phone, so the whole column fits with room to spare.
    #if os(tvOS)
    private let spacing: CGFloat = 0
    private let fontSize: CGFloat = 21
    private let cell: CGFloat = 32
    private let leadingInset: CGFloat = 20
    #else
    // Phone: taller cells make the letters easier to hit (Logan 2026-09-05).
    private let spacing: CGFloat = 0
    private let fontSize: CGFloat = 12
    private let cell: CGFloat = 21
    private let leadingInset: CGFloat = 6
    #endif
}

#if os(tvOS)
// MARK: - Hero focus plumbing (tvOS)

/// Hands the carousel's FocusState binding down to each page so its Resume
/// button can be focused programmatically.
private struct HeroFocusBindingKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: FocusState<String?>.Binding? = nil
}

extension EnvironmentValues {
    var heroFocusBinding: FocusState<String?>.Binding? {
        get { self[HeroFocusBindingKey.self] }
        set { self[HeroFocusBindingKey.self] = newValue }
    }
}

extension View {
    func focusedHeroPage(_ binding: FocusState<String?>.Binding) -> some View {
        environment(\.heroFocusBinding, binding)
    }
}
#endif

extension Notification.Name {
    /// A tab handled Menu itself and found nothing to do; MainTabView runs
    /// its normal Menu routing (switch to Live TV, etc.).
    static let aerioTabMenuPassthrough = Notification.Name("aerioTabMenuPassthrough")
    /// MainTabView got Menu while the current tab had scrolled its bar
    /// away: the tab scrolls back to the top and shows the bar.
    static let aerioTabScrollToTop = Notification.Name("aerioTabScrollToTop")
    /// iPhone/iPad: the user tapped the tab they are already on. The tab
    /// brings itself home: a pushed page pops first, otherwise its main
    /// scroll container animates to the top and the floating bar re-expands.
    /// userInfo["tab"] is the AppTab rawValue, so a tab only reacts to its
    /// own re-tap. Posted once per tap (never during a scroll) by
    /// MainTabView's selection binding.
    static let aerioTabReselected = Notification.Name("aerioTabReselected")
    /// tvOS: Down from the nav circles on Live TV; the tab focuses its entry
    /// point (Channel Preview description or the first channel).
    static let aerioLiveTVEntryFromTop = Notification.Name("aerioLiveTVEntryFromTop")
}

#if os(tvOS)
/// Poster focus for the Movies tab: scale only. TVCardButtonStyle adds a
/// 12pt drop shadow on focus, which re-rasterizes the whole scaling card
/// every frame of the focus animation; with the scroll animating at the
/// same time (pills -> first tile row) that was the remaining stutter
/// (Time Profiler 2026-09-03: main thread idle, so rendering cost). The
/// accent ring on the poster itself is the focus indicator.
/// Bottom inset the tvOS poster / recording grids reserve so the LAST
/// row's caption clears the screen edge (Logan 2026-09-11: title and year
/// were cut off). The focus engine scrolls the focused cell's frame into
/// view and nothing more, and the focus style scales the cell 1.08, so the
/// caption needs room of its own: the two caption lines (44 pt title slot +
/// 2 spacing + 20 year + 4 bottom padding = 70) plus 40 pt of breathing
/// room. tvOS only - the phone and iPad grids keep their own insets.
let tvPosterGridBottomInset: CGFloat = 110

struct MoviesPosterFocusStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(8)
            .scaleEffect(isFocused ? 1.08 : 1.0)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}
#endif

#if os(tvOS)
/// App-wide diagnostic tracer (started once in AerioApp): logs every focus
/// move and every remote press on tvOS. Standing rule: on any tvOS focus
/// or nav complaint, read this trace before changing code.
@MainActor
final class TVFocusTracer {
    static let shared = TVFocusTracer()
    private var token: NSObjectProtocol?

    func start() {
        guard token == nil else { return }
        Self.installPressLogging()
        token = NotificationCenter.default.addObserver(
            forName: UIFocusSystem.didUpdateNotification, object: nil, queue: .main
        ) { note in
            guard let ctx = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext else { return }
            func desc(_ item: UIFocusItem?) -> String {
                guard let item else { return "nil" }
                let name = String(describing: type(of: item))
                // Every focus item has a frame in its container's space;
                // convert to window space when it is a view.
                var f = item.frame
                var label = ""
                if let v = item as? UIView {
                    f = v.convert(v.bounds, to: nil)
                    label = v.accessibilityLabel ?? (v as? UIButton)?.currentTitle ?? ""
                } else if let container = item.parentFocusEnvironment as? UIView {
                    f = container.convert(item.frame, to: nil)
                }
                return "\(name)\(label.isEmpty ? "" : "(\(label))") @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))"
            }
            let heading: String
            switch ctx.focusHeading {
            case .up: heading = "UP"
            case .down: heading = "DOWN"
            case .left: heading = "LEFT"
            case .right: heading = "RIGHT"
            case .next: heading = "NEXT"
            case .previous: heading = "PREV"
            default: heading = "none"
            }
            debugLog("[FOCUS] \(heading): \(desc(ctx.previouslyFocusedItem)) -> \(desc(ctx.nextFocusedItem))")
            // Feeds the press-to-focus leg of the [INPUT] line.
            InputProbe.noteFocusChange()
        }
        debugLog("[FOCUS] tracer on")
    }

    func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
        debugLog("[FOCUS] tracer off")
    }

    /// Logs every remote press the app receives (swizzled
    /// UIApplication.sendEvent), so a press that moved no focus still
    /// shows up. Installed once; only logs while the tracer is on.
    static var pressLoggingInstalled = false
    static func installPressLogging() {
        guard !pressLoggingInstalled else { return }
        pressLoggingInstalled = true
        let cls: AnyClass = UIApplication.self
        guard let original = class_getInstanceMethod(cls, #selector(UIApplication.sendEvent(_:))),
              let swizzled = class_getInstanceMethod(cls, #selector(UIApplication.aerio_sendEvent(_:))) else { return }
        method_exchangeImplementations(original, swizzled)
    }
    var isOn: Bool { token != nil }

    /// Time of the most recent remote press-down. Programmatic refocus
    /// uses it to tell a focus steal from the user's own move.
    static var lastPressAt = Date.distantPast

    /// The item the tvOS focus engine actually holds right now (type,
    /// label, window frame). @FocusState readbacks can report a write the
    /// engine later overrode; this is the authoritative check.
    static func focusedItemDescription() -> String {
        guard let item = focusedItem() else { return "nil" }
        let name = String(describing: type(of: item))
        var f = item.frame
        var label = ""
        if let v = item as? UIView {
            f = v.convert(v.bounds, to: nil)
            label = v.accessibilityLabel ?? (v as? UIButton)?.currentTitle ?? ""
        }
        return "\(name)\(label.isEmpty ? "" : "(\(label))") @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))"
    }

    /// True when focus sits on the system tab bar (a UITabBarButton or
    /// anything inside the tab bar), i.e. it escaped the guide.
    static func focusIsOnTabBar() -> Bool {
        guard let item = focusedItem() else { return false }
        if String(describing: type(of: item)).contains("TabBar") { return true }
        var v = item as? UIView
        while let cur = v {
            if cur is UITabBar { return true }
            v = cur.superview
        }
        return false
    }

    /// The engine holds some item. False when the scene is in the background
    /// or no focus system exists; a refocus cannot act then, so a nil
    /// @FocusState readback is not a steal.
    static var engineHasFocus: Bool { focusedItem() != nil }

    private static func focusedItem() -> UIFocusItem? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return window.flatMap { UIFocusSystem.focusSystem(for: $0)?.focusedItem }
    }
}

extension UIApplication {
    @objc func aerio_sendEvent(_ event: UIEvent) {
        if event.type == .presses, let presses = (event as? UIPressesEvent)?.allPresses {
            // Guide key rows: Left/Right edges, recorded whether or not the
            // tracer logs (the guide fires a remapped short arrow at release).
            for press in presses { GuideArrowPressEdges.record(press) }
            if presses.contains(where: { $0.phase == .began }) { TVFocusTracer.lastPressAt = Date() }
        }
        if event.type == .presses, let presses = (event as? UIPressesEvent)?.allPresses, TVFocusTracer.shared.isOn {
            for press in presses where press.phase == .began || press.phase == .ended {
                let name: String
                switch press.type {
                case .upArrow: name = "UP"
                case .downArrow: name = "DOWN"
                case .leftArrow: name = "LEFT"
                case .rightArrow: name = "RIGHT"
                case .select: name = "SELECT"
                case .menu: name = "MENU"
                case .playPause: name = "PLAY/PAUSE"
                default: name = "type=\(press.type.rawValue)"
                }
                let env = UIApplication.shared.connectedScenes
                    .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
                let focused = env.flatMap { UIFocusSystem.focusSystem(for: $0)?.focusedItem }
                let f = focused.map { String(describing: type(of: $0)) } ?? "nil"
                let wins = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
                let winDesc = wins.map { "\(type(of: $0))\($0.isKeyWindow ? "*" : "")@\(Int($0.windowLevel.rawValue))\($0.isHidden ? "h" : "")" }.joined(separator: ",")
                debugLog("[PRESS] \(name) \(press.phase == .began ? "began" : "ended") focused=\(f) key=\(env.map { String(describing: type(of: $0)) } ?? "nil") windows=[\(winDesc)]")
                // Start the input-to-frame clock on the DOWN edge only; the
                // matching [INPUT] line lands on the first presented frame.
                if press.phase == .began { InputProbe.begin(name) }
            }
        }
        // Multiview Move Tile owns every press while a tile is moving.
        if event.type == .presses, let presses = (event as? UIPressesEvent)?.allPresses,
           MainActor.assumeIsolated({ MultiviewRelocateInput.intercept(presses) }) {
            return
        }
        aerio_sendEvent(event)
    }
}

/// UIKit-side facts the SwiftUI focus engine cannot report.
enum TVFocusBridge {
    /// True when the tab pill titled `preferredTitle` is within the window
    /// (the TabView slides the bar above the top edge once content scrolls).
    @MainActor
    static func isTabBarOnScreen(preferredTitle: String) -> Bool {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
            .first else { return true }
        var pill: UIView?
        func walk(_ v: UIView) {
            if pill != nil { return }
            if String(describing: type(of: v)) == "UITabBarButton",
               (v.accessibilityLabel ?? "") == preferredTitle { pill = v; return }
            for s in v.subviews { walk(s) }
        }
        walk(window)
        guard let pill else { return true }
        let f = pill.convert(pill.bounds, to: nil)
        return f.minY >= 0 && !pill.isHidden && pill.alpha > 0
    }
}
#endif

#if os(tvOS)
/// Group and season pills on the library tabs and series page: the guide's
/// pill shape; on focus a white ring when selected, accent when not (Logan
/// 2026-09-05). The guide keeps TVGroupPillButtonStyle and its own ruling.
struct MoviesPillStyle: ButtonStyle {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let isSelected: Bool
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(isSelected ? .appBackground : (isFocused ? .white : .textSecondary))
            .padding(.horizontal, 26)
            .padding(.vertical, 13)
            .background(Capsule().fill(isSelected ? Color.accentPrimary : Color.elevatedBackground))
            // Selected: white ring. Unselected: accent ring (Logan 2026-09-05).
            .overlay(Capsule().stroke(isSelected ? Color.white : Color.accentPrimary, lineWidth: isFocused ? 3 : 0))
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .opacity(isFocused || isSelected ? 1.0 : 0.85)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}
#endif


#if os(iOS)
/// The genre, provider and collection pills of Movies and TV Shows on a phone or iPad: Android's
/// GenrePill, 15 pt medium in an 18 by 7 capsule, filled with the accent when selected.
struct MediaGenrePill: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let label: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .scaledFont(.system(size: 15, weight: .medium))
                .foregroundColor(isSelected ? .appBackground : .textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 18)
                .padding(.vertical, 7)
                .background(Capsule().fill(isSelected ? Color.accentPrimary : Color.elevatedBackground))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
#endif

#if os(iOS)
/// Applies the phone rail's park offset and fade. The ONLY observer of the
/// rail state, so a show/hide flip re-renders this modifier's content and
/// not the tab.
#endif

/// Applies Settings > Movies & TV Shows > Display Scale (`uiScale`,
/// 0.85 to 1.5) to a Movies or TV Shows page by multiplying the inherited
/// `aerioTextScale`, mirroring Android's `WithDisplayScale` (fontScale x scale).
struct VODDisplayScale: ViewModifier {
    @AppStorage("uiScale") private var uiScale: Double = 1.0
    @Environment(\.aerioTextScale) private var textScale

    func body(content: Content) -> some View {
        let clamped = CGFloat(max(0.85, min(1.5, uiScale)))
        content.environment(\.aerioTextScale, textScale * clamped)
    }
}


/// Dispatcharr M3U account id -> display name for the provider pills,
/// fetched once per server off the main actor and kept for the process.
/// Invalidated when the server changes (the key carries the server id and
/// base URL) and on a sync pull (syncManagerDidReceiveRemoteServers), so a
/// playlist edited elsewhere refetches. A failed fetch is not cached, so the
/// next Movies or TV Shows appearance retries.
@MainActor
final class VODProviderNameCache {
    static let shared = VODProviderNameCache()

    struct Request: Hashable {
        let serverID: String
        let baseURL: String
        let apiKey: String
        let userAgent: String
        let authMode: DispatcharrAuthHeaderMode
        var key: String { serverID + "|" + baseURL }
    }

    private var byServer: [String: [Int: String]] = [:]
    private var inFlight: [String: Task<[Int: String]?, Never>] = [:]
    private var syncObserver: NSObjectProtocol?

    private init() {
        syncObserver = NotificationCenter.default.addObserver(
            forName: .syncManagerDidReceiveRemoteServers, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.byServer.isEmpty else { return }
                debugLog("[VOD] provider names: cache cleared (sync pull)")
                self.byServer.removeAll()
            }
        }
    }

    func invalidateAll() { byServer.removeAll() }

    func names(for request: Request) async -> [Int: String] {
        let key = request.key
        if let cached = byServer[key] { return cached }
        let task: Task<[Int: String]?, Never>
        if let running = inFlight[key] {
            task = running
        } else {
            task = Task.detached(priority: .utility) {
                let api = DispatcharrAPI(baseURL: request.baseURL,
                                         auth: .apiKey(request.apiKey),
                                         userAgent: request.userAgent,
                                         authMode: request.authMode)
                guard let accounts = try? await api.getM3UAccounts() else { return nil }
                var map: [Int: String] = [:]
                for a in accounts {
                    // Skip the locked built-in "custom" account and disabled
                    // ones (Logan 2026-09-04: "custom" showed up as a provider).
                    if a.locked == true || a.isActive == false { continue }
                    if a.name?.lowercased() == "custom" { continue }
                    map[a.id] = (a.name?.isEmpty == false) ? a.name! : "Provider \(a.id)"
                }
                return map
            }
            inFlight[key] = task
        }
        let result = await task.value
        inFlight[key] = nil
        guard let result else { return byServer[key] ?? [:] }
        byServer[key] = result
        debugLog("[VOD] provider names: \(result.count) providers cached for server \(request.serverID.prefix(8))")
        return result
    }
}

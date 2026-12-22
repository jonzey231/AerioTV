import SwiftUI

extension EnvironmentValues {
    /// Which of the two views the playlist's page is showing; nil when there is only the one page.
    @Entry var mediaSubTab: MediaSubTab? = nil
}

/// The views of the Movies and TV Shows tabs. Browse holds the collections, studios and
/// networks, which used to sit in the For You scroll where they were hard to find.
enum MediaSubTab: String, CaseIterable {
    case forYou = "For You"
    case library = "Library"
    case browse = "Browse"
}

/// A pick made outside the playlist's page (Browse, the seasonal pill) for that page to act on:
/// a collection filters its library, a title opens on it.
@MainActor final class MediaBrowsePick: ObservableObject {
    static let shared = MediaBrowsePick()
    @Published var collection: SeasonalCollection?
    /// A studio or network to filter the library by.
    @Published var brand: Brand?
    @Published var openItem: VODDisplayItem?
    /// The collection filtering the Movies library now, so the holiday shortcut beside the views
    /// can step aside while its own chip is showing.
    @Published var activeCollection: SeasonalCollection?
    /// Set by the holiday shortcut to clear the library's collection filter.
    @Published var clearCollection = false
}

/// The playlist's side of a request server title: the request server does not know what the
/// playlist has, so without this such a title would still say "Request".
/// The playlist title whose page should start playing: "Play from Playlist" pressed on another page.
@MainActor enum MediaAutoPlay {
    static var pendingID: String?
}

struct PlaylistLookup {
    let store: VODStore
    let open: (VODDisplayItem) -> Void

    /// Opens the title's page and starts it.
    @MainActor func play(_ item: VODDisplayItem) {
        MediaAutoPlay.pendingID = item.id
        open(item)
    }

    /// For a title page opened from a sheet, which has to close too before the copy can show.
    func closing(_ close: @escaping () -> Void) -> PlaylistLookup {
        PlaylistLookup(store: store, open: { item in close(); open(item) })
    }

    /// The playlist's copy of a media server title, looked for the same way.
    @MainActor func copy(of item: ServerItem) async -> VODDisplayItem? {
        let kind: VODItemType = item.type == .show ? .series : .movie
        if let id = item.tmdbId, !id.isEmpty, let hit = await store.itemsByTMDBID(kind: kind, tmdbIDs: [id])[id] { return hit }
        let name = VODCatalogStore.normalized(item.title)
        let rows = await store.allByNormalizedTitle(kind: kind, titles: [name])[name] ?? []
        return Self.byName(tmdbId: item.tmdbId, name: name, year: item.year, rows: rows)
    }

    /// The name and year lookup, by the same rules as the match.
    static func byName(tmdbId: String?, name: String, year: Int?, rows: [VODDisplayItem]) -> VODDisplayItem? {
        let id = PlaylistNameMatch.pick(tmdbId: tmdbId, name: name, year: year, rows: rows.map { row in
            PlaylistNameMatch.Row(id: row.id, tmdbId: row.type == .movie ? row.movie?.tmdbID : row.series?.tmdbID,
                                  year: Int(row.releaseYear))
        })
        return id.flatMap { id in rows.first { $0.id == id } }
    }

    /// The playlist's copies, by TMDB id, then by name when the years do not differ.
    @MainActor func copies(of titles: [SeerrTitle], movies: Bool) async -> [Int: VODDisplayItem] {
        guard !titles.isEmpty else { return [:] }
        let kind: VODItemType = movies ? .movie : .series
        let byID = await store.itemsByTMDBID(kind: kind, tmdbIDs: titles.map { String($0.tmdbId) })
        let byName = await store.allByNormalizedTitle(
            kind: kind, titles: titles.map { VODCatalogStore.normalized($0.title) })
        var out: [Int: VODDisplayItem] = [:]
        for title in titles {
            if let hit = byID[String(title.tmdbId)] {
                out[title.tmdbId] = hit
            } else {
                let name = VODCatalogStore.normalized(title.title)
                out[title.tmdbId] = Self.byName(tmdbId: String(title.tmdbId), name: name, year: title.year,
                                                rows: byName[name] ?? [])
            }
        }
        return out
    }
}

/// For You when the playlist has nothing for this tab.
struct MediaForYouView: View {
    let kind: PlexKind

    var body: some View {
        NavigationStack {
            ScrollView { MediaForYouRows(kind: kind, showsContinue: true).padding(.vertical, 12) }
                .overlay(alignment: .top) { MSReadyBanner() }
        }
    }
}

/// What is waiting, ready, popular and new. Rows from the request server show only with one
/// connected, and rows from the media server only with that.
struct MediaForYouRows: View {
    let kind: PlexKind
    var playlist: PlaylistLookup? = nil
    /// Plex's own Continue Watching row, only where there is no playlist page: there Plex's
    /// titles join the playlist's Continue Watching, one card per title.
    var showsContinue = false
    /// Which rows this instance draws. The playlist's page puts its own rows between them, in
    /// Android's For You order: Ready to Watch, Recommended for You, the discover rows and New in
    /// Your Library, the Watchlist (TV), then My Requests.
    var part: Part = .all
    enum Part { case all, ready, discover, waiting }
    @State private var copies: [Int: VODDisplayItem] = [:]
    @ObservedObject private var m = MediaServerManager.shared
    @State private var selected: SeerrTitle?
    @State private var detail: ServerItem?
    @State private var playing: PlexPlayTarget?
    @State private var arrivals: [(item: ServerItem, label: String)] = []
    /// The profile switch `arrivals` were read for: another profile's are never shown.
    @State private var arrivalsFor = -1
    @State private var suggestions: [SeerrTitle] = []

    private var movies: Bool { kind == .movies }
    private var requests: [OpenRequest] { m.openRequests.filter { $0.title.isMovie == movies } }
    private var continueHere: [PlexContinueEntry] { m.continueEntries.filter { movies ? !$0.isShow : $0.isShow } }

    var body: some View {
        // A child's profile sees no request prompts: none of the request server's rows.
        let asks = m.mayRequest
        LazyVStack(alignment: .leading, spacing: 22) {
        if showsContinue && part == .all { continueRow }
        if part == .all || part == .ready {
            MSRow(title: "Ready to Watch", isEmpty: !asks || !requests.contains { $0.state == .ready }) {
                ForEach(requests.filter { $0.state == .ready }, id: \.title.key) { r in requestCard(r) }
            }
        }
        // With a playlist library its page carries one Recommended for You row, its own titles
        // and these in turn; without one these are the row.
        if part == .all && asks && playlist == nil { suggestionRow }
        if part == .all || part == .discover {
        if asks {
            ForEach(movies ? m.discoverMovies : m.discoverShows) { row in
                MSRow(title: row.title, isEmpty: row.items.isEmpty) {
                    ForEach(row.items) { title in card(title) }
                }
            }
        }
        // Studios and networks moved to Browse, beside For You.
        MSRow(title: "New in Your Library", isEmpty: arrivals.isEmpty) {
            ForEach(arrivals, id: \.item.ratingKey) { arrival in
                Button { detail = arrival.item } label: {
                    MSPosterCard(imageURL: m.plexPoster(arrival.item.thumb), headers: m.serverImageHeaders(m.plexPoster(arrival.item.thumb)),
                                 title: arrival.item.title, note: arrival.label)
                }
                .buttonStyle(MSPosterButtonStyle())
            }
        }
        }
        if part == .all || part == .waiting {
            MSRow(title: "My Requests", isEmpty: !asks || !requests.contains { $0.state != .ready }) {
                ForEach(requests.filter { $0.state != .ready }, id: \.title.key) { r in requestCard(r) }
            }
        }
            if part == .all || part == .discover {
                if m.discoverLoading || (m.libraryLoading && !m.libraryLoaded) { ProgressView().frame(maxWidth: .infinity) }
            }
        }
        .task(id: loadKey) { await load() }
        .sheet(item: $selected) { title in NavigationStack { SeerrTitleView(title: title, playlist: playlist) } }
        .sheet(item: $detail) { item in NavigationStack { ServerTitlePage(item: item, playlist: playlist?.closing { detail = nil }) } }
        .fullScreenCover(item: $playing) { PlexPlayerView(target: $0) }
    }

    @ViewBuilder private var suggestionRow: some View {
        MSRow(title: "Recommended for You", isEmpty: suggestions.isEmpty) {
            ForEach(suggestions) { title in card(title) }
        }
    }

    private var loadKey: String {
        let base = "\(VODStore.shared.catalogRevision)|\(m.profileSwitches)"
        return part == .ready || part == .waiting ? base + "|\(requests.map(\.title.key))" : base
    }

    private func load(force: Bool = false) async {
        // The request rows read what the discover part loads; they only look up the playlist's copies.
        if part == .ready || part == .waiting {
            let shown = requests.map(\.seerrTitle)
            copies = await playlist?.copies(of: shown, movies: movies) ?? [:]
            return
        }
        // A catalog change while something plays (the tab stays mounted under the player) waits
        // until playback ends: these reads must never compete with it.
        while !force && MediaServerManager.playbackActive {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
        }
        if force { await m.reloadLibrary() } else { await m.loadLibraryIfNeeded() }
        await m.refreshDiscover()
        await m.refreshRequests(force: force)
        // Nothing answered: the row stays as it was, unless it was another profile's.
        let found = await m.newArrivals(movies: movies, force: force)
        if found != nil || arrivalsFor != m.profileSwitches {
            arrivals = found ?? []
            arrivalsFor = m.profileSwitches
        }
        suggestions = playlist == nil ? await m.suggestions(movies: movies) : []
        let shown = (movies ? m.discoverMovies : m.discoverShows).flatMap(\.items) + suggestions
            + requests.filter { $0.title.isMovie == movies }.map(\.seerrTitle)
        copies = await playlist?.copies(of: shown, movies: movies) ?? [:]
    }

    @ViewBuilder private var continueRow: some View {
        MSRow(title: "Continue Watching", isEmpty: continueHere.isEmpty) {
            ForEach(continueHere) { entry in
                Button {
                    playing = PlexPlayTarget(item: entry.item, startMs: entry.item.viewOffsetMs)
                } label: {
                    MSPosterCard(imageURL: m.plexPoster(entry.thumb), headers: m.serverImageHeaders(m.plexPoster(entry.thumb)),
                                 title: entry.title, subtitle: entry.subtitle, note: SourceBadge.of(onPlex: true, inPlaylist: false),
                                 progress: entry.progress)
                }
                .buttonStyle(MSPosterButtonStyle())
                .contextMenu {
                    // Every play action names where it plays from.
                    Button(entry.playLabel) {
                        playing = PlexPlayTarget(item: entry.item, startMs: entry.item.viewOffsetMs)
                    }
                    if entry.item.viewOffsetMs > 0 {
                        Button(ContinueLabels.fromBeginning(server: entry.serverName, named: true)) {
                            playing = PlexPlayTarget(item: entry.item, startMs: 0, fromStart: true)
                        }
                    }
                    Button("Remove from Continue Watching", role: .destructive) { m.hideFromContinue(entry) }
                }
            }
        }
    }

    private func card(_ title: SeerrTitle) -> some View {
        SeerrCard(title: title, inPlaylist: copies[title.tmdbId] != nil) { open(title) }
    }

    /// What the library has opens the same page a search result does; only what it lacks opens
    /// the request page.
    private func open(_ title: SeerrTitle) {
        if let copy = copies[title.tmdbId], let playlist {
            playlist.open(copy)
        } else if let hit = m.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) {
            detail = hit
        } else {
            selected = title
        }
    }

    private func requestCard(_ r: OpenRequest) -> some View {
        Button {
            open(r.seerrTitle)
        } label: {
            MSPosterCard(imageURL: m.posterURL(tmdbPath: r.title.posterPath), title: r.title.title, note: MSRequestCopy.label(r))
        }
        .buttonStyle(MSPosterButtonStyle())
        .contextMenu {
            if RequestRules.isClearable(r.state) {
                Button("Remove", role: .destructive) { m.dismissRequest(key: r.title.key) }
            }
        }
    }
}

extension OpenRequest {
    /// The request server's title it is for, to open its page.
    var seerrTitle: SeerrTitle {
        SeerrTitle(tmdbId: title.tmdbId, isMovie: title.isMovie, title: title.title, year: title.year,
                   posterPath: title.posterPath, overview: nil, status: .unknown, download: nil)
    }
}

/// A request server title, saying whether it is already there or can be asked for.
struct SeerrCard: View {
    let title: SeerrTitle
    var inPlaylist = false
    let open: () -> Void
    @ObservedObject private var m = MediaServerManager.shared

    var body: some View {
        let onServer = m.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) != nil
        let available = title.status == .available || title.status == .partiallyAvailable
        // Partly there stays partly there, unless the playlist is another place to look.
        let partly = title.status == .partiallyAvailable && !inPlaylist
        let badge = (partly ? SourceBadge.partPlex : SourceBadge.of(onPlex: onServer || available, inPlaylist: inPlaylist))
            ?? DiscoverBadge.of(status: title.status, download: title.download) ?? "Request"
        Button(action: open) {
            MSPosterCard(imageURL: m.posterURL(tmdbPath: title.posterPath), title: title.title,
                         subtitle: title.year.map(String.init),
                         note: m.downloadTag(isMovie: title.isMovie, title: title.title, year: title.year,
                                             tmdbId: title.tmdbId) ?? badge)
        }
        .buttonStyle(MSPosterButtonStyle())
    }
}

/// The most popular titles from one studio or network, with a sort.
/// The studio or network to show again once the title opened from it is closed.
@MainActor enum MediaBrandReturn {
    static var pending: Brand?
}

struct BrandTitlesView: View {
    let brand: Brand
    var playlist: PlaylistLookup? = nil
    @State private var copies: [Int: VODDisplayItem] = [:]
    @ObservedObject private var m = MediaServerManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var titles: [SeerrTitle] = []
    @State private var loading = true
    @State private var sort = "Popular"
    @State private var selected: SeerrTitle?
    @State private var onServer: ServerItem?

    private var sorted: [SeerrTitle] {
        switch sort {
        case "Title": return titles.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case "Year": return titles.sorted { ($0.year ?? 0) > ($1.year ?? 0) }
        default: return titles
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Sort", selection: $sort) {
                    ForEach(["Popular", "Title", "Year"], id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.segmented)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: msPosterWidth), spacing: msRowSpacing, alignment: .top)], spacing: msRowSpacing) {
                    ForEach(sorted) { title in
                        SeerrCard(title: title, inPlaylist: copies[title.tmdbId] != nil) {
                            if let copy = copies[title.tmdbId], let playlist {
                                // The playlist's page opens under this sheet, so it has to close.
                                MediaBrandReturn.pending = brand
                                dismiss()
                                playlist.open(copy)
                            } else if let hit = m.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) {
                                onServer = hit
                            } else {
                                selected = title
                            }
                        }
                    }
                }
                if loading { ProgressView().frame(maxWidth: .infinity) }
                else if titles.isEmpty { Text("No results.").foregroundStyle(.secondary) }
            }
            .padding(msEdge)
        }
        .navigationTitle(brand.label)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .task {
            titles = await m.titles(of: brand)
            copies = await playlist?.copies(of: titles, movies: brand.isStudio) ?? [:]
            loading = false
        }
        .sheet(item: $selected) { title in
            NavigationStack { SeerrTitleView(title: title, playlist: playlist?.closing { dismiss() }) }
        }
        .sheet(item: $onServer) { item in NavigationStack { ServerTitlePage(item: item, playlist: playlist?.closing { dismiss() }) } }
    }
}

/// Search results from the request server alone, as a grid of cards, for a tab with no playlist
/// library and no media server. Draws nothing without a request server or a query.
struct RequestSearchRow: View {
    let kind: PlexKind
    let query: String
    var playlist: PlaylistLookup? = nil
    /// The playlist results on screen. Their server can return titles the stored catalog lacks.
    var shown: [VODDisplayItem] = []
    @ObservedObject private var m = MediaServerManager.shared
    @State private var results: [SeerrTitle] = []
    @State private var selected: SeerrTitle?

    var body: some View {
        let missing = m.mayRequest ? results.filter { !isShown($0) } : []
        // Cards in a grid like any search result, not a row of their own.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: msPosterWidth), spacing: msRowSpacing, alignment: .top)],
                  spacing: msRowSpacing) {
            ForEach(missing) { title in SeerrCard(title: title) { selected = title } }
        }
        .padding(.horizontal, msEdge)
        .task(id: query) { await search() }
        .sheet(item: $selected) { title in NavigationStack { SeerrTitleView(title: title) } }
    }

    private func isShown(_ title: SeerrTitle) -> Bool {
        let name = VODCatalogStore.normalized(title.title)
        let rows = shown.filter { VODCatalogStore.normalized($0.name) == name }
        return PlaylistLookup.byName(tmdbId: String(title.tmdbId), name: name, year: title.year, rows: rows) != nil
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard m.mayRequest, q.count >= 2 else { results = []; return }
        // Wait for a pause in typing.
        try? await Task.sleep(nanoseconds: 400_000_000)
        if Task.isCancelled { return }
        let movies = kind == .movies
        let found: [SeerrTitle]
        if let brand = Brand.named(q, movies: movies) { found = await m.titles(of: brand) }
        else { found = await m.search(q) }
        if Task.isCancelled { return }
        let mine = await playlist?.copies(of: found, movies: movies) ?? [:]
        results = found.filter { $0.isMovie == movies && mine[$0.tmdbId] == nil && m.plexItem(tmdbId: $0.tmdbId, isMovie: movies) == nil }
    }
}

/// Browse: the request server's studios or networks and, on Movies with a playlist library, the
/// holiday collections, as rows of tiles (shelves on TV). TV Shows lists its networks first. A pick
/// narrows Library: a collection or a studio or network becomes its filter, shown as a chip.
struct MediaBrowseView: View {
    let kind: PlexKind
    /// Whether the playlist has a library the collections can filter.
    let showCollections: Bool
    let onCollection: (SeasonalCollection) -> Void
    /// A studio or network filters the library. Nil with no playlist library to filter: the tile
    /// then opens the titles on a page of their own.
    var onBrand: ((Brand) -> Void)? = nil
    var playlist: PlaylistLookup? = nil
    @ObservedObject private var m = MediaServerManager.shared
    @State private var brand: Brand?

    private var movies: Bool { kind == .movies }
    private var collections: [SeasonalCollection] {
        showCollections && movies ? SeasonalCollection.ordered(month: Calendar.current.component(.month, from: Date())) : []
    }
    /// Studios and networks are the request server's, so a child's profile has none.
    private var brands: [Brand] { m.mayRequest ? Brand.of(movies: movies) : [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BrowseTileMetrics.sectionSpacing) {
                if movies {
                    collectionsSection
                    brandsSection
                } else {
                    brandsSection
                    collectionsSection
                }
                if collections.isEmpty && brands.isEmpty {
                    Text(m.isChildProfile ? "Nothing to browse yet."
                         : "Nothing to browse yet. Connect a request server for studios and networks.")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, msEdge)
                }
            }
            .padding(.vertical, 12)
        }
        .sheet(item: $brand) { b in NavigationStack { BrandTitlesView(brand: b, playlist: playlist) } }
        // Back from a title opened out of a studio or network: show that one again.
        .onAppear {
            guard onBrand == nil, m.mayRequest, let back = MediaBrandReturn.pending,
                  Brand.of(movies: movies).contains(where: { $0.id == back.id }) else { return }
            MediaBrandReturn.pending = nil
            brand = back
        }
    }

    @ViewBuilder private var collectionsSection: some View {
        if !collections.isEmpty {
            let month = Calendar.current.component(.month, from: Date())
            section(BrowseCopy.collections) {
                ForEach(collections) { c in
                    tile(title: c.label, symbol: c.emoji, note: c.months.contains(month) ? BrowseCopy.thisSeason : nil,
                         art: .collection(c)) { onCollection(c) }
                }
            }
        }
    }

    @ViewBuilder private var brandsSection: some View {
        if !brands.isEmpty {
            section(BrowseCopy.brandsTitle(movies: movies)) {
                ForEach(brands) { b in
                    tile(title: b.label, symbol: nil, note: nil, art: .brand(b)) {
                        if let onBrand { onBrand(b) } else { brand = b }
                    }
                }
            }
        }
    }

    /// A titled row of tiles that scrolls sideways, like the poster rows.
    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: BrowseTileMetrics.titleSpacing) {
            Text(title)
                .scaledFont(.headlineSmall)
                .foregroundColor(.textPrimary)
                .padding(.horizontal, msEdge)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: BrowseTileMetrics.spacing) { content() }
                    .padding(.horizontal, msEdge)
                    #if os(tvOS)
                    .padding(.vertical, 20)
                    #endif
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    private func tile(title: String, symbol: String?, note: String?, art: BrowseArtSubject?,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            BrowseTileFace(title: title, symbol: symbol, note: note, art: art)
                .frame(width: BrowseTileMetrics.width)
        }
        // A logo hides the name on the tile; the button still says it.
        .accessibilityLabel(note.map { "\(title), \($0)" } ?? title)
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
    }
}

/// Browse tile sizes, the same on every AerioTV app (TV in tvOS points, twice Android's dp).
enum BrowseTileMetrics {
    #if os(tvOS)
    static let width: CGFloat = 300
    static let height: CGFloat = 168
    static let spacing: CGFloat = 28
    static let titleSpacing: CGFloat = 8
    static let sectionSpacing: CGFloat = 28
    #else
    static let width: CGFloat = 150
    static let height: CGFloat = 92
    static let spacing: CGFloat = 10
    static let titleSpacing: CGFloat = 8
    static let sectionSpacing: CGFloat = 22
    #endif
}

/// The picked collection, studio or network over the library, with its count; pressing it clears
/// the pick. A tinted capsule with a small X on phones, a selected pill on TV.
struct BrowsePickChip: View {
    let label: String
    let count: Int?
    let onClear: () -> Void

    var body: some View {
        #if os(tvOS)
        Button(action: onClear) {
            Text(BrowseCopy.pickChip(label, count: count) + "  \u{00D7}")
                .scaledFont(.system(size: 22, weight: .medium))
        }
        .buttonStyle(MoviesPillStyle(isSelected: true))
        .accessibilityLabel("Clear \(label)")
        #else
        Button(action: onClear) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.accentPrimary)
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 12))
                        .foregroundColor(Color.contrastText(.textSecondary))
                }
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.textPrimary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.textPrimary.opacity(0.14)))
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.accentPrimary.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear \(label)")
        #endif
    }
}

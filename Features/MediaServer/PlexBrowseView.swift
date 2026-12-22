import SwiftUI

/// Which kind of Plex title a browse screen shows.
enum PlexKind { case movies, shows }

/// The Plex side of the Movies and TV Shows tabs: Continue Watching, requests that are ready,
/// recently added and the whole library. It sits above the playlist's own catalog, which is not
/// changed by it.
struct PlexBrowseView: View {
    let kind: PlexKind
    @ObservedObject private var m = MediaServerManager.shared
    @State private var playing: PlexPlayTarget?
    @State private var detail: ServerItem?
    /// A request the server does not have yet, opened on the request server's page.
    @State private var requested: SeerrTitle?
    @State private var query = ""
    /// The query once typing pauses, and the library sorted once per change of the library: the
    /// grid used to sort the whole Plex library on every body pass, so on every keystroke.
    @State private var settledQuery = ""
    @State private var sorted: [ServerItem] = []

    private var library: [ServerItem] { kind == .movies ? m.plexMovies : m.plexShows }
    private var filtered: [ServerItem] {
        let q = settledQuery.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? sorted : sorted.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }
    private var libraryStamp: String { "\(library.count)|\(library.first?.ratingKey ?? "")|\(library.last?.ratingKey ?? "")" }
    private var continueHere: [PlexContinueEntry] {
        m.continueEntries.filter { kind == .movies ? !$0.isShow : $0.isShow }
    }
    private var recent: [ServerItem] { m.recentlyAdded.filter { kind == .movies ? $0.type == .movie : $0.type == .show } }
    private var requests: [OpenRequest] { m.openRequests.filter { $0.title.isMovie == (kind == .movies) } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if m.libraryLoading && !m.libraryLoaded && m.silentServers.isEmpty { ProgressView().frame(maxWidth: .infinity).padding(.top, 40) }
                continueRow
                requestsRow
                MSRow(title: "Recently Added", isEmpty: recent.isEmpty) {
                    ForEach(recent) { item in posterButton(item) }
                }
                if !library.isEmpty {
                    Text(kind == .movies ? "All Movies" : "All TV Shows")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, msEdge)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: msPosterWidth), spacing: msRowSpacing, alignment: .top)], spacing: msRowSpacing) {
                        ForEach(filtered) { item in posterButton(item) }
                    }
                    .padding(.horizontal, msEdge)
                }
                RequestSearchRow(kind: kind, query: query)
                if m.libraryLoaded && library.isEmpty {
                    Text(MediaServerCopy.nothingHere)
                        .foregroundStyle(.secondary)
                        .padding(msEdge)
                }
            }
            .padding(.vertical, 12)
        }
        .overlay(alignment: .top) { MSReadyBanner() }
        #if os(iOS)
        .searchable(text: $query, prompt: MediaServerCopy.search(movies: kind == .movies))
        #endif
        .task {
            await m.loadLibraryIfNeeded()
            await m.refreshRequests()
        }
        .task(id: libraryStamp) {
            let items = library
            sorted = await Task.detached(priority: .userInitiated) {
                items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }.value
        }
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            if !Task.isCancelled { settledQuery = query }
        }
        #if os(iOS)
        .refreshable { await m.reloadLibrary() }
        #endif
        .sheet(item: $detail) { item in
            NavigationStack { ServerTitlePage(item: item) }
        }
        .sheet(item: $requested) { title in NavigationStack { SeerrTitleView(title: title) } }
        .fullScreenCover(item: $playing) { target in PlexPlayerView(target: target) }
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
                    Button("Details") { detail = entry.isShow ? showItem(for: entry) : entry.item }
                    Button("Remove from Continue Watching", role: .destructive) { m.hideFromContinue(entry) }
                }
            }
        }
    }

    @ViewBuilder private var requestsRow: some View {
        MSRow(title: "My Requests", isEmpty: requests.isEmpty || !m.mayRequest) {
            ForEach(requests, id: \.title.key) { r in
                let hit = m.plexItem(tmdbId: r.title.tmdbId, isMovie: r.title.isMovie)
                Button {
                    if let hit { detail = hit } else { requested = r.seerrTitle }
                } label: {
                    MSPosterCard(imageURL: m.posterURL(tmdbPath: r.title.posterPath),
                                 title: r.title.title, note: MSRequestCopy.label(r))
                }
                .buttonStyle(MSPosterButtonStyle())
                .contextMenu {
                    if RequestRules.isClearable(r.state) {
                        Button("Remove", role: .destructive) { m.dismissRequest(key: r.title.key) }
                    }
                }
            }
        }
    }

    private func showItem(for entry: PlexContinueEntry) -> ServerItem {
        entry.item.showKey.flatMap { m.library.find($0, isMovie: false) } ?? entry.item
    }

    private func posterButton(_ item: ServerItem) -> some View {
        Button { detail = item } label: {
            MSPosterCard(imageURL: m.plexPoster(item.thumb), headers: m.serverImageHeaders(m.plexPoster(item.thumb)),
                         title: item.title, subtitle: item.year.map(String.init),
                         note: SourceBadge.of(onPlex: true, inPlaylist: false))
        }
        .buttonStyle(MSPosterButtonStyle())
    }
}

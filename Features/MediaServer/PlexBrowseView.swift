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
                if m.libraryLoading && !m.libraryLoaded { ProgressView().frame(maxWidth: .infinity).padding(.top, 40) }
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
            NavigationStack { PlexDetailView(item: item) }
        }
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
                    if let hit { detail = hit }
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

/// A title's page: the same header as every movie and show page, then a show's episodes.
struct PlexDetailView: View {
    @State var item: ServerItem
    /// Given where the playlist can be opened from, so its copy is offered too.
    var playlist: PlaylistLookup? = nil
    /// Set when "Play from Plex" was pressed for a show on another page.
    var autoPlay = false
    @State private var autoPlayed = false
    @State private var playlistCopy: VODDisplayItem?
    @ObservedObject private var m = MediaServerManager.shared
    @Environment(\.dismiss) private var dismiss
    /// Each server's episodes of the show, by that server's key for it.
    @State private var episodesOf: [String: [ServerItem]] = [:]
    @State private var playing: PlexPlayTarget?
    @State private var seerrDetail: SeerrDetail?
    @State private var requestNote: String?
    /// The show's server did not answer for its episodes: said so, with Retry, rather than none shown.
    @State private var episodesFailed = false
    @FocusState private var firstFocused: Bool

    private var isShow: Bool { item.type == .show }
    private var episodes: [ServerItem] { episodesOf[item.ratingKey] ?? [] }
    private var next: (item: ServerItem, resuming: Bool)? { PlexNextEpisode.pick(episodes) }
    /// This title on every server that has it, in the order servers are offered. This page's own is
    /// the one read in full.
    private var copies: [ServerItem] { m.copies(of: item).map { $0.ratingKey == item.ratingKey ? item : $0 } }

    private static func resumes(_ movie: ServerItem) -> Bool { movie.viewOffsetMs > 0 && movie.viewCount == 0 }

    /// A movie part way through, or the show's next episode part way through.
    private var resuming: Bool {
        isShow ? next?.resuming == true : Self.resumes(item)
    }

    private var plays: [DetailPlay] {
        var list: [DetailPlay] = []
        for copy in copies {
            let server = ServerRef.label(of: copy.ratingKey)
            if !isShow {
                let resuming = Self.resumes(copy)
                list.append(DetailPlay(
                    label: resuming ? "Resume from \(server)" : "Play from \(server)",
                    detail: resuming ? DetailCopy.timeLeft(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil,
                    progress: resuming ? DetailCopy.progress(positionMs: copy.viewOffsetMs, durationMs: copy.durationMs) : nil
                ) { playing = PlexPlayTarget(item: copy, startMs: resuming ? copy.viewOffsetMs : 0) })
            } else if let n = PlexNextEpisode.pick(episodesOf[copy.ratingKey] ?? []) {
                list.append(DetailPlay(
                    label: "\(n.resuming ? "Resume" : "Play") S\(n.item.season ?? 0) E\(n.item.episode ?? 0) from \(server)"
                ) { playing = PlexPlayTarget(item: n.item, startMs: n.item.viewOffsetMs) })
            }
        }
        if let copy = playlistCopy {
            list.append(DetailPlay(label: "Play from Playlist") {
                dismiss()
                playlist?.play(copy)
            })
        }
        return list
    }

    private var actions: [DetailAction] {
        var list: [DetailAction] = []
        if isShow, let copy = playlistCopy {
            list.append(DetailAction(label: "Episodes in Playlist", icon: .episodes, tvRow: true) {
                dismiss()
                playlist?.open(copy)
            })
        }
        if isShow {
            // The list below shows one server's episodes; the others are a press away.
            for copy in copies where copy.ratingKey != item.ratingKey {
                list.append(DetailAction(label: "Episodes on \(ServerRef.label(of: copy.ratingKey))", icon: .episodes, tvRow: true) {
                    item = copy
                    Task { await loadFull() }
                })
            }
        }
        if m.mayRequest, isShow, let d = seerrDetail, d.seasons.contains(where: { $0.requestable }) {
            list.append(DetailAction(label: "Request Missing Seasons", icon: .request, accent: true, tvRow: true) {
                Task { await requestMore(d) }
            })
        }
        if resuming {
            list.append(DetailAction(label: "Start Over", icon: .startOver) {
                if isShow {
                    if let n = next { playing = PlexPlayTarget(item: n.item, startMs: 0, fromStart: true) }
                } else {
                    playing = PlexPlayTarget(item: item, startMs: 0, fromStart: true)
                }
            })
        }
        let inContinue = isShow ? m.isInContinue(show: item.ratingKey) : m.isInContinue(movie: item.ratingKey)
        if inContinue {
            list.append(DetailAction(label: "Remove from Continue Watching", icon: .remove, danger: true) {
                if isShow {
                    m.hideFromContinue(show: item.ratingKey, lastViewedAt: item.lastViewedAt)
                } else {
                    m.hideFromContinue(movie: item.ratingKey, lastViewedAt: item.lastViewedAt)
                }
                firstFocused = true
            })
        }
        return list
    }

    private var meta: [String] {
        var parts: [String] = []
        if let y = item.year { parts.append(String(y)) }
        if !isShow, item.durationMs > 0 { parts.append("\((item.durationMs + 59_999) / 60_000) min") }
        return parts
    }

    /// Only once the show has been started is its next episode date worth a line.
    private var nextEpisodeLine: String? {
        guard isShow, episodes.contains(where: { $0.viewCount > 0 || $0.viewOffsetMs > 0 }) else { return nil }
        return NextEpisodeText.of(seerrDetail?.nextEpisode)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                DetailHeader(
                    art: DetailArt(url: m.plexPoster(item.thumb, width: 600), headers: m.serverImageHeaders(m.plexPoster(item.thumb, width: 600))),
                    title: item.title, meta: meta, rating: nil, plot: item.summary,
                    badges: [DetailCopy.sourceBadge(onServer: true, inPlaylist: playlistCopy != nil)],
                    plays: plays, status: nil, actions: actions, firstFocus: $firstFocused)
                Group {
                    if let note = nextEpisodeLine {
                        Text(note).scaledFont(.callout).foregroundColor(Color.contrastText(.textTertiary))
                    }
                    if let requestNote {
                        Text(requestNote).scaledFont(.footnote).foregroundColor(Color.contrastText(.textSecondary))
                    }
                    if isShow && !episodes.isEmpty { episodeList }
                    if isShow && episodes.isEmpty && episodesFailed { episodesRetry }
                }
                .padding(.horizontal, msEdge)
            }
            .padding(.bottom, msEdge)
        }
        .background(Color.appBackground.ignoresSafeArea())
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
        }
        .task {
            await load()
            firstFocused = true
        }
        .task(id: VODStore.shared.catalogRevision) { playlistCopy = await playlist?.copy(of: item) }
        // What was watched moves the next episode and the progress: read again once the server has it.
        .fullScreenCover(item: $playing, onDismiss: {
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                await refreshAfterPlay()
            }
        }) { PlexPlayerView(target: $0) }
    }

    private var episodesRetry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(ServerRef.label(of: item.ratingKey)) did not answer, so the episodes could not be shown.")
                .scaledFont(.callout).foregroundColor(Color.contrastText(.textSecondary))
            Button("Retry") {
                Task {
                    m.retryServer(of: item.ratingKey)
                    await loadEpisodes()
                }
            }
        }
    }

    private var episodeList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Episodes").scaledFont(.title3.weight(.semibold)).foregroundColor(.textPrimary)
            ForEach(episodes) { ep in
                Button {
                    playing = PlexPlayTarget(item: ep, startMs: ep.viewOffsetMs)
                } label: {
                    HStack {
                        Text("S\(ep.season ?? 0) E\(ep.episode ?? 0)  \(ep.title)").lineLimit(1)
                        Spacer()
                        if ep.viewCount > 0 { Image(systemName: "checkmark.circle") }
                    }
                    .foregroundColor(.textPrimary)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #endif
            }
        }
    }

    private func load() async {
        async let others: Void = loadOtherEpisodes()
        await loadFull()
        await loadEpisodes()
        if autoPlay, !autoPlayed, let n = next {
            autoPlayed = true
            playing = PlexPlayTarget(item: n.item, startMs: n.item.viewOffsetMs)
        }
        if m.seerrConnected, let id = item.tmdbId.flatMap(Int.init) {
            seerrDetail = await m.detail(tmdbId: id, isMovie: !isShow)
        }
        await others
    }

    private func loadEpisodes() async {
        guard isShow else { return }
        let show = item
        let found = await m.episodes(of: show)
        // Another server's copy may have been picked while this one answered.
        guard item.ratingKey == show.ratingKey else { return }
        if let found { episodesOf[show.ratingKey] = found }
        episodesFailed = found == nil
    }

    private func refreshAfterPlay() async {
        await loadFull()
        await loadEpisodes()
        await loadOtherEpisodes()
    }

    private func loadFull() async {
        let shown = item
        // Another server's copy may have been picked while this one answered.
        guard var full = await m.fullItem(shown.ratingKey), item.ratingKey == shown.ratingKey else { return }
        if full.tmdbId == nil { full.tmdbId = shown.tmdbId }
        item = full
    }

    /// The show's episodes on the other servers, all asked at once.
    private func loadOtherEpisodes() async {
        guard isShow else { return }
        let manager = m
        let shows = copies.filter { $0.ratingKey != item.ratingKey }
        await withTaskGroup(of: (String, [ServerItem]?).self) { group in
            for show in shows { group.addTask { (show.ratingKey, await manager.episodes(of: show)) } }
            // A server that did not answer keeps what it showed.
            for await (key, found) in group { if let found { episodesOf[key] = found } }
        }
    }

    private func requestMore(_ d: SeerrDetail) async {
        let missing = d.seasons.filter(\.requestable).map(\.number)
        let result = await m.request(tmdbId: d.title.tmdbId, isMovie: false, seasons: missing)
        requestNote = MSRequestCopy.result(result)
        seerrDetail = await m.detail(tmdbId: d.title.tmdbId, isMovie: false)
    }
}

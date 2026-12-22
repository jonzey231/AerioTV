import SwiftUI

/// One title on the request server: the same header as every movie and show page, then for a show
/// each season.
struct SeerrTitleView: View {
    let title: SeerrTitle
    var playlist: PlaylistLookup? = nil
    @State private var copy: VODDisplayItem?
    @ObservedObject private var m = MediaServerManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var detail: SeerrDetail?
    @State private var note: String?
    @State private var busy = false
    @State private var playing: PlexPlayTarget?
    @State private var episodes: ServerItem?
    @State private var startsEpisode = false
    @FocusState private var firstFocused: Bool

    private var current: SeerrTitle { detail?.title ?? title }
    private var plexHit: ServerItem? { m.plexItem(tmdbId: title.tmdbId, isMovie: title.isMovie) }
    /// The title on every server that has it, in the order servers are offered.
    private var serverCopies: [ServerItem] { plexHit.map { m.copies(of: $0) } ?? [] }
    private var action: TitleAction {
        TitleActions.of(playable: plexHit != nil, status: current.status, download: current.download)
    }
    private var missing: [SeerrSeason] { detail?.seasons.filter(\.requestable) ?? [] }
    private var arrived: Bool { m.readyBoard.ready.contains { $0.key == title.id } }
    /// The request ended without arriving (declined or failed), so it can be taken off My Requests.
    private var clearable: Bool { m.openRequests.contains { $0.title.key == title.id && RequestRules.isClearable($0.state) } }

    /// Every place this can be watched from.
    private var plays: [DetailPlay] {
        var list: [DetailPlay] = []
        if case .play = action {
          for hit in serverCopies {
            let server = ServerRef.label(of: hit.ratingKey)
            if title.isMovie {
                let resuming = hit.viewOffsetMs > 0 && hit.viewCount == 0
                list.append(DetailPlay(
                    label: PlaySourceLabel.resume(server: server, positionMs: hit.viewOffsetMs),
                    detail: resuming ? DetailCopy.timeLeft(positionMs: hit.viewOffsetMs, durationMs: hit.durationMs) : nil,
                    progress: resuming ? DetailCopy.progress(positionMs: hit.viewOffsetMs, durationMs: hit.durationMs) : nil
                ) { playing = PlexPlayTarget(item: hit, startMs: hit.viewOffsetMs) })
            } else {
                list.append(DetailPlay(label: "Play from \(server)") {
                    startsEpisode = true
                    episodes = hit
                })
            }
          }
        }
        if let copy {
            let left = title.isMovie ? WatchProgressManager.getResumePosition(vodID: copy.id, serverID: copy.serverID.uuidString) ?? 0 : 0
            list.append(DetailPlay(label: PlaySourceLabel.resume(server: "Playlist", positionMs: Int64(left))) {
                dismiss()
                playlist?.play(copy)
            })
        }
        return list
    }

    private var canRequest: Bool {
        // A child's profile is never asked to request, wherever this page was opened from.
        guard m.mayRequest else { return false }
        let askable: Bool
        switch action {
        case .request: askable = true
        case .play(let more): askable = more
        default: askable = false
        }
        return askable && (title.isMovie || !missing.isEmpty)
    }

    private func requestAction(hasPlays: Bool) -> DetailAction? {
        guard canRequest else { return nil }
        let label: String
        if busy { label = "Requesting..." }
        else if !title.isMovie && missing.count == (detail?.seasons.count ?? 0) { label = "Request All Seasons" }
        else if !title.isMovie { label = "Request Missing Seasons" }
        else if hasPlays { label = DetailCopy.getOnServer }
        else { label = DetailCopy.request }
        return DetailAction(label: label, icon: .request, accent: true, tvRow: true) {
            guard !busy else { return }
            send(seasons: title.isMovie ? nil : missing.map(\.number))
        }
    }

    var body: some View {
        let plays = self.plays
        let request = requestAction(hasPlays: !plays.isEmpty)
        var actions: [DetailAction] = []
        // With nothing to play the request is the big button; otherwise it joins the round ones.
        if let request, !plays.isEmpty { actions.append(request) }
        if !title.isMovie, let copy {
            actions.append(DetailAction(label: "Episodes in Playlist", icon: .episodes, tvRow: true) {
                dismiss()
                playlist?.open(copy)
            })
        }
        if !title.isMovie, case .play = action {
            for hit in serverCopies {
                actions.append(DetailAction(label: "Episodes on \(ServerRef.label(of: hit.ratingKey))", icon: .episodes, tvRow: true) {
                    startsEpisode = false
                    episodes = hit
                })
            }
        }
        if arrived {
            actions.append(DetailAction(label: "Remove from Ready to Watch", icon: .remove) { m.dismissRequest(key: title.id) })
        }
        if clearable {
            actions.append(DetailAction(label: "Remove from My Requests", icon: .remove) { m.dismissRequest(key: title.id) })
        }
        var status = DetailCopy.statusCard(action, now: Date())
        if status == nil, plays.isEmpty, request == nil,
           m.mayRequest || action != .request,
           let label = DetailCopy.statusLabel(action, now: Date()) {
            status = DetailStatus(title: label, percent: nil, detail: nil)
        }
        #if os(tvOS)
        // A remote needs somewhere to stand: with nothing to press, the status takes the focus.
        if plays.isEmpty, request == nil, actions.isEmpty, let card = status {
            actions.append(DetailAction(label: card.title, icon: .info, tvRow: true) {})
            status = nil
        }
        #endif
        let onServer = plexHit != nil
        let inPlaylist = copy != nil
        var badges: [String] = []
        if onServer || inPlaylist || canRequest { badges.append(DetailCopy.sourceBadge(onServer: onServer, inPlaylist: inPlaylist)) }
        if let s = DetailCopy.statusBadge(action) { badges.append(s) }

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                DetailHeader(
                    art: DetailArt(url: m.posterURL(tmdbPath: current.posterPath)),
                    title: current.title,
                    meta: [current.year.map(String.init), title.isMovie ? "Movie" : "Series"].compactMap { $0 },
                    rating: current.rating.map { String(format: "%.1f", $0) }, plot: current.overview, badges: badges, plays: plays, status: status,
                    actions: actions, request: plays.isEmpty ? request : nil,
                    requestHint: plays.isEmpty && request != nil && title.isMovie ? DetailCopy.requestHint : nil,
                    firstFocus: $firstFocused)
                Group {
                    if let note {
                        Text(note).scaledFont(.footnote).foregroundColor(Color.contrastText(.textSecondary))
                    }
                    if !title.isMovie, let seasons = detail?.seasons, !seasons.isEmpty { seasonList(seasons) }
                }
                .padding(.horizontal, msEdge)
            }
            .padding(.bottom, msEdge)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .task(id: VODStore.shared.catalogRevision) {
            copy = await playlist?.copies(of: [title], movies: title.isMovie)[title.tmdbId]
            detail = await m.detail(tmdbId: title.tmdbId, isMovie: title.isMovie)
            await m.refreshRequests()
            firstFocused = true
        }
        .sheet(item: $episodes) { item in NavigationStack { ServerTitlePage(item: item, playlist: playlist?.closing { episodes = nil; dismiss() }, autoPlay: startsEpisode) } }
        .fullScreenCover(item: $playing) { PlexPlayerView(target: $0) }
    }

    private func send(seasons: [Int]?) {
        busy = true
        Task {
            let result = await m.request(tmdbId: title.tmdbId, isMovie: title.isMovie, seasons: seasons)
            note = MSRequestCopy.result(result)
            detail = await m.detail(tmdbId: title.tmdbId, isMovie: title.isMovie)
            busy = false
        }
    }

    private func seasonList(_ seasons: [SeerrSeason]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Seasons").scaledFont(.title3.weight(.semibold)).foregroundColor(.textPrimary)
            ForEach(seasons, id: \.number) { s in
                HStack {
                    Text("Season \(s.number)").foregroundColor(.textPrimary)
                    Spacer()
                    if s.available { Text(SourceBadge.plex).foregroundColor(Color.contrastText(.textSecondary)) }
                    else if s.requested { Text("Requested").foregroundColor(Color.contrastText(.textSecondary)) }
                    else if m.mayRequest {
                        Button("Request") { send(seasons: [s.number]) }
                            .disabled(busy)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}

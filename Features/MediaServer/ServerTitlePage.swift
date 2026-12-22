import SwiftUI

/// The playlist's models for a title only a media server has, so it opens on the same page as a
/// playlist title (`VODDetailView`). See `ServerShowSource` for the rules.
@MainActor enum ServerTitleItems {
    /// The page item for a server movie or show: a stand-in, id "ms:<global key>".
    static func item(_ title: ServerItem) -> VODDisplayItem {
        let id = ServerShowSource.pageID(title.ratingKey)
        if title.type == .show { return VODDisplayItem(series: series(title, pageID: id, episodes: [])) }
        return VODDisplayItem(movie: movie(title, pageID: id))
    }

    /// The page item for a stand-in id, when the server title it names is in the library.
    static func item(pageID: String, isMovie: Bool) -> VODDisplayItem? {
        guard let key = ServerShowSource.key(id: pageID, serverID: ServerOnlyMarks.standInServerID),
              let title = MediaServerManager.shared.library.find(key, isMovie: isMovie) else { return nil }
        return item(title)
    }

    private static func poster(_ thumb: String?) -> URL? { MediaServerManager.shared.plexPoster(thumb, width: 600) }

    static func movie(_ title: ServerItem, pageID: String) -> VODMovie {
        var movie = VODMovie(
            id: pageID, name: title.title, posterURL: poster(title.thumb), backdropURL: nil,
            rating: "", plot: title.summary ?? "", genre: "", releaseDate: title.year.map(String.init) ?? "",
            duration: ServerShowSource.runtime(title.durationMs),
            cast: "", director: "", imdbID: "", categoryID: "", categoryName: "",
            streamURL: nil, containerExtension: "", serverID: MoviesHeroPage.plexStandIn)
        movie.tmdbID = title.tmdbId ?? ""
        if title.addedAt > 0 { movie.addedAt = Date(timeIntervalSince1970: TimeInterval(title.addedAt)) }
        return movie
    }

    /// The show with its seasons. Each episode's id is its global key, so it plays from its server.
    static func series(_ show: ServerItem, pageID: String, episodes: [ServerItem]) -> VODSeries {
        let seasons = ServerShowSource.seasons(episodes).map { season in
            VODSeason(id: "\(pageID)#\(season.number)", seasonNumber: season.number, episodes: season.episodes.map { ep in
                VODEpisode(
                    id: ep.ratingKey, seriesID: pageID, title: ep.title,
                    seasonNumber: season.number, episodeNumber: ep.episode ?? 0,
                    plot: ep.summary ?? "", duration: ServerShowSource.runtime(ep.durationMs),
                    posterURL: MediaServerManager.shared.plexPoster(ep.thumb, width: 600),
                    streamURL: nil, containerExtension: "", serverID: MoviesHeroPage.plexStandIn)
            })
        }
        var series = VODSeries(
            id: pageID, name: show.title, posterURL: poster(show.thumb), backdropURL: nil,
            rating: "", plot: show.summary ?? "", genre: "", releaseDate: show.year.map(String.init) ?? "",
            cast: "", director: "", categoryID: "", categoryName: "",
            serverID: MoviesHeroPage.plexStandIn, seasons: seasons, episodeCount: episodes.count)
        series.tmdbID = show.tmdbId ?? ""
        if show.addedAt > 0 { series.addedAt = Date(timeIntervalSince1970: TimeInterval(show.addedAt)) }
        return series
    }
}

/// A media server title's page, opened over another page: the playlist's own page when the
/// playlist has the title too, else the same page for the server's copy. There is no separate
/// server page for a title any more.
struct ServerTitlePage: View {
    let item: ServerItem
    /// Where the playlist's copy is looked for.
    var playlist: PlaylistLookup? = nil
    /// "Play from <server>" was pressed on another page: it plays from the server as soon as it opens.
    var autoPlay = false
    @State private var shown: VODDisplayItem?
    @State private var isPlaying = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let shown {
                VODDetailView(item: shown, isPlaying: $isPlaying)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.appBackground.ignoresSafeArea())
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
        }
        .task {
            guard shown == nil else { return }
            // Playing from the server keeps the server's page, whatever the playlist has.
            let copy = autoPlay ? nil : await playlist?.copy(of: item)
            let page = copy ?? ServerTitleItems.item(item)
            if autoPlay { MediaAutoPlay.pendingID = page.id }
            shown = page
        }
    }
}

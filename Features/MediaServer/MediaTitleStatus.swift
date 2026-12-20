import SwiftUI

/// What the media server and the request server add to a playlist title's page: Plex's copy and,
/// for a show, the episode it would play next; or, when Plex lacks the title, where a request for
/// it stands. Ported from the Android app (ondemand/TitleDetailParts.kt, mediaserver/RequestCopy.kt).
@MainActor
final class PlaylistTitleSources: ObservableObject {
    /// Plex's episode to play next of a show it has, and whether it continues part way.
    @Published private(set) var serverNext: (item: ServerItem, resuming: Bool)?
    /// A request's state for a title Plex lacks: Request, Requested or Downloading. Nil when there is
    /// nothing to offer or say.
    @Published private(set) var requestAction: TitleAction?
    /// The request server's title, for its page.
    @Published private(set) var requestTitle: SeerrTitle?
    /// When a show being watched has its next episode.
    @Published private(set) var nextEpisodeLine: String?

    private var m: MediaServerManager { MediaServerManager.shared }

    /// `watching`: the show has been started here, so its next episode date is worth a line.
    func load(isMovie: Bool, title: String, year: Int?, tmdbId: String?, watching: Bool) async {
        await m.loadLibraryIfNeeded()
        let copy = m.plexCopy(isMovie: isMovie, title: title, year: year, tmdbId: tmdbId)
        if !isMovie, let copy {
            serverNext = PlexNextEpisode.pick(await m.episodes(of: copy))
        } else {
            serverNext = nil
        }
        guard m.seerrConnected else {
            requestAction = nil
            requestTitle = nil
            nextEpisodeLine = nil
            return
        }
        var id = tmdbId.flatMap(Int.init)
        let needsRequest = copy == nil
        let needsNext = !isMovie && watching
        if id == nil && (needsRequest || needsNext) {
            id = await m.findTmdbId(isMovie: isMovie, title: title, year: year)
        }
        guard let id, needsRequest || needsNext, let detail = await m.detail(tmdbId: id, isMovie: isMovie) else {
            requestAction = nil
            requestTitle = nil
            nextEpisodeLine = nil
            return
        }
        nextEpisodeLine = needsNext ? NextEpisodeText.of(detail.nextEpisode) : nil
        // Plex has it by the request server's id even if the playlist's name did not match.
        guard needsRequest, m.plexItem(tmdbId: id, isMovie: isMovie) == nil else {
            requestAction = nil
            requestTitle = nil
            return
        }
        let action = TitleActions.of(playable: false, status: detail.title.status, download: detail.title.download)
        switch action {
        case .request, .requested, .downloading:
            requestAction = action
            requestTitle = detail.title
        default:
            requestAction = nil
            requestTitle = nil
        }
    }
}

extension MediaServerManager {
    /// The media server's copy of a playlist title, by TMDB id, else by name and year.
    func plexCopy(isMovie: Bool, title: String, year: Int?, tmdbId: String?) -> ServerItem? {
        let library = isMovie ? plexMovies : plexShows
        if let tmdbId, !tmdbId.isEmpty, let hit = library.first(where: { $0.tmdbId == tmdbId }) { return hit }
        let clean = LibraryTitle.clean(title)
        // A name alone must also agree on the year.
        guard year != nil else { return nil }
        let named = library.filter { $0.year == year && LibraryTitle.clean($0.title) == clean }
        // One film under that name, and not one that says it is another.
        guard named.count == 1, let hit = named.first else { return nil }
        if let tmdbId, !tmdbId.isEmpty, let theirs = hit.tmdbId, theirs != tmdbId { return nil }
        return hit
    }

    /// "Downloading 31%" while a title this person asked for is on its way. Matched by TMDB id when the
    /// card has one, else by name and year.
    func downloadTag(isMovie: Bool, title: String, year: Int?, tmdbId: Int? = nil) -> String? {
        let name = LibraryTitle.clean(title)
        let match = openRequests.first { request in
            guard request.state == .downloading, request.title.isMovie == isMovie else { return false }
            if let tmdbId { return request.title.tmdbId == tmdbId }
            return year != nil && request.title.year == year && LibraryTitle.clean(request.title.title) == name
        }
        guard let match else { return nil }
        return match.percent.map { "Downloading \($0)%" } ?? "Downloading"
    }

    func downloadTag(_ item: VODDisplayItem) -> String? {
        downloadTag(isMovie: item.type == .movie, title: VODDisplayItem.strippingTrailingYears(item.name),
                    year: Int(item.releaseYear))
    }

    /// A playlist card's badge anywhere it shows: a download first, then where it plays from.
    func posterBadge(_ item: VODDisplayItem) -> String? {
        downloadTag(item) ?? libraryBadge(item)
    }

    /// Where a playlist card plays from, on every poster. Nil with no server set up.
    func libraryBadge(_ item: VODDisplayItem) -> String? {
        guard seerrConnected || !plexMovies.isEmpty || !plexShows.isEmpty else { return nil }
        let isMovie = item.type == .movie
        // Called for each card as the grid draws it; a 2,600-title collection used to scan the
        // whole Plex library per card, so the lookup goes through an index built once.
        let copy = plexCopyIndex(isMovie: isMovie).copy(
            tmdbId: isMovie ? item.movie?.tmdbID : item.series?.tmdbID,
            cleanTitle: LibraryTitle.clean(VODDisplayItem.strippingTrailingYears(item.name)),
            year: Int(item.releaseYear))
        return SourceBadge.of(onPlex: copy != nil, inPlaylist: true)
    }
}

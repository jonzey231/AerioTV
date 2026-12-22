import SwiftUI
import UIKit

// Shared pieces of the media server screens: posters, cards, rows and the focus style. Plain
// SwiftUI that builds for both iOS and tvOS.

#if os(tvOS)
let msPosterWidth: CGFloat = 220
let msRowSpacing: CGFloat = 32
let msEdge: CGFloat = 60
#else
let msPosterWidth: CGFloat = 120
let msRowSpacing: CGFloat = 12
let msEdge: CGFloat = 16
#endif
let msPosterHeight: CGFloat = msPosterWidth * 1.5
/// A poster in a For You row, the same width as Android's (110 on a phone).
#if os(tvOS)
let msRowPosterWidth: CGFloat = 220
#else
let msRowPosterWidth: CGFloat = 110
#endif

/// Refuses a redirect: the sign-in would go along to wherever it points (as `URLSessionMediaTransport`).
private final class MSNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Fetches a poster off the main actor. Plex posters need the sign-in header; TMDB posters need none.
/// One asked for with a sign-in is not followed anywhere else.
func msFetchImageData(url: URL, headers: [String: String]) async -> Data? {
    var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    guard let (data, response) = try? await URLSession.shared.data(for: request, delegate: headers.isEmpty ? nil : MSNoRedirect()),
          let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
    return data
}

@MainActor
final class MSImageCache {
    static let shared = MSImageCache()
    private let cache = NSCache<NSURL, UIImage>()
    init() { cache.countLimit = 300 }
    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func store(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

struct MSRemoteImage: View {
    let url: URL?
    var headers: [String: String] = [:]
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.gray.opacity(0.25)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else { image = nil; return }
        if let cached = MSImageCache.shared.image(for: url) { image = cached; return }
        guard let data = await msFetchImageData(url: url, headers: headers), let img = UIImage(data: data) else { return }
        MSImageCache.shared.store(img, for: url)
        image = img
    }
}

/// Grows a little under focus on tvOS and dims while pressed.
struct MSPosterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MSPosterButtonBody(configuration: configuration)
    }

    private struct MSPosterButtonBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused

        var body: some View {
            configuration.label
                .scaleEffect(focused ? 1.08 : 1)
                .opacity(configuration.isPressed ? 0.75 : 1)
                .animation(.easeOut(duration: 0.15), value: focused)
        }
    }
}

private func msBadgeColors(_ kind: BadgeKind) -> (fill: Color, ink: Color) {
    switch kind {
    case .request: return (Color(red: 0.23, green: 0.61, blue: 1), .white)
    case .requested: return (Color(red: 1, green: 0.69, blue: 0.13), Color(red: 0.14, green: 0.09, blue: 0))
    case .downloading: return (Color(red: 0.55, green: 0.36, blue: 0.96), .white)
    case .available: return (Color(red: 0.13, green: 0.66, blue: 0.38), .white)
    case .playlist: return (Color(red: 0.06, green: 0.71, blue: 0.68), Color(red: 0, green: 0.13, blue: 0.12))
    case .other: return (Color(red: 0.13, green: 0.15, blue: 0.2).opacity(0.9), .white)
    }
}

/// The colored pill over a poster's corner.
struct MSBadge: View {
    let note: String

    var body: some View {
        // Android's StatusBadge: 8 bold on a phone, a capsule with a soft shadow, 5 in from the corner.
        let colors = msBadgeColors(BadgeKind.of(note))
        #if os(tvOS)
        let size: CGFloat = 16, h: CGFloat = 12, v: CGFloat = 4, inset: CGFloat = 10
        #else
        let size: CGFloat = 8, h: CGFloat = 7, v: CGFloat = 2, inset: CGFloat = 5
        #endif
        Text(note)
            .font(.system(size: size, weight: .bold))
            .lineLimit(1)
            // "Media Server + Playlist" shrinks to fit a narrow poster rather than losing its end;
            // a badge that fits is drawn at full size.
            .minimumScaleFactor(0.75)
            .foregroundStyle(colors.ink)
            .padding(.horizontal, h).padding(.vertical, v)
            .background(colors.fill, in: Capsule())
            .shadow(radius: 3)
            .padding(inset)
    }
}

/// A poster with a title under it, an optional note over the corner and an optional progress bar.
struct MSPosterCard: View {
    let imageURL: URL?
    var headers: [String: String] = [:]
    let title: String
    var subtitle: String? = nil
    var note: String? = nil
    var progress: Double? = nil

    var body: some View {
        // The same card as the library grid's (VODPosterCard, Android's MediaPosterCard): 8 pt
        // corners, the title in two centered lines, the year or note line under it.
        VStack(alignment: .center, spacing: 6) {
            MSRemoteImage(url: imageURL, headers: headers)
                .frame(width: msRowPosterWidth, height: msRowPosterWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if let note { MSBadge(note: note) }
                }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .padding(8)
                    }
                }
            Text(title)
                .scaledFont(.labelSmall)
                .foregroundColor(.textPrimary)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
                .frame(width: msRowPosterWidth, alignment: .top)
            Text(subtitle ?? "\u{00A0}")
                #if os(tvOS)
                .scaledFont(.system(size: 16, weight: .medium).subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
                #else
                .scaledFont(.system(size: 10).subtext())
                .foregroundColor(Color.contrastText(.textTertiary))
                #endif
                .lineLimit(1)
                .frame(width: msRowPosterWidth)
                .padding(.bottom, 4)
        }
    }
}

/// A titled horizontal row. Nothing is drawn for an empty row.
struct MSRow<Content: View>: View {
    let title: String
    let isEmpty: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        if !isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                // The same section title as the playlist's rows.
                Text(title)
                    .scaledFont(.headlineSmall)
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, msEdge)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: msRowSpacing) { content() }
                        .padding(.horizontal, msEdge)
                        .padding(.vertical, 8)
                }
            }
        }
    }
}

extension MediaServerManager {
    /// A server's poster scaled by it, or nil until that server has been reached.
    func plexPoster(_ thumb: String?, width: Int = 300) -> URL? {
        guard let thumb else { return nil }
        return currentSession(tag: ServerRef.thumb(thumb).tag)?.posterURL(thumb: thumb, width: width)
    }

    /// The sign-in an image needs: that of the server its address is on, and nothing for any other
    /// address, so one server's token never reaches another.
    func serverImageHeaders(_ url: URL?) -> [String: String] {
        guard let url else { return [:] }
        for tag in setUpTags {
            if let server = currentSession(tag: tag), ServerAddress.holds(url, base: server.baseURL) { return server.playbackHeaders }
        }
        return [:]
    }
}

/// The small banner shown while the app is open when a request has just arrived.
struct MSReadyBanner: View {
    @ObservedObject private var manager = MediaServerManager.shared

    var body: some View {
        if let title = manager.readyBanner {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                Text("\(title.title) is ready to watch")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: title.key) {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                manager.readyBanner = nil
            }
        }
    }
}

// MARK: Plex titles the playlist lacks (Android `serverOnly`)

extension MediaServerManager {
    /// The server's movies or shows whose title holds every word of `query`; all of them for an
    /// empty query.
    func plexTitles(movies: Bool, matching query: String = "") -> [ServerItem] {
        let all = movies ? plexMovies : plexShows
        let words = LibraryTitle.clean(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return all }
        return all.filter { item in
            let name = LibraryTitle.clean(item.title)
            return words.allSatisfy { name.contains($0) }
        }
    }
}

extension PlaylistLookup {
    /// The ones of `items` the playlist has no copy of, by the same TMDB id then name and year
    /// rules as `copy(of:)`, read in two batched queries. A title both have stays one tile, the
    /// playlist's; these are the tiles to add beside it.
    @MainActor func serverOnly(_ items: [ServerItem], movies: Bool) async -> [ServerItem] {
        guard !items.isEmpty else { return [] }
        let kind: VODItemType = movies ? .movie : .series
        let ids = items.compactMap { $0.tmdbId }.filter { !$0.isEmpty }
        let byID = ids.isEmpty ? [:] : await store.itemsByTMDBID(kind: kind, tmdbIDs: ids)
        let left = items.filter { item in item.tmdbId.map { byID[$0] == nil } ?? true }
        guard !left.isEmpty else { return [] }
        let names = left.map { VODCatalogStore.normalized($0.title) }
        let byName = await store.allByNormalizedTitle(kind: kind, titles: Array(Set(names)))
        return zip(left, names).compactMap { item, name in
            Self.byName(tmdbId: item.tmdbId, name: name, year: item.year, rows: byName[name] ?? []) == nil ? item : nil
        }
    }
}

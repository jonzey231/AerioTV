import SwiftUI
import UIKit

/// Which Browse tile wants art.
enum BrowseArtSubject {
    case brand(Brand)
    case collection(SeasonalCollection)

    var key: String {
        switch self {
        case .brand(let b): return BrowseArtParse.key(b)
        case .collection(let c): return BrowseArtParse.collectionKey(c.rawValue)
        }
    }

    /// A logo is drawn in white and centered; a backdrop fills the tile.
    var isLogo: Bool {
        if case .brand = self { return true }
        return false
    }
}

/// Art for the Browse tiles from TMDB, read once per tile and kept in memory and in
/// UserDefaults: a studio's logo or a holiday's backdrop rarely changes. A miss (no key, offline,
/// nothing found) is not kept, so it tries again next time. With TMDB off or no key a tile keeps
/// its plain look. TMDB's terms allow its images in apps that credit it, which the Movies and TV
/// Shows pages do.
@MainActor final class BrowseArtStore: ObservableObject {
    static let shared = BrowseArtStore()
    @Published private(set) var urls: [String: URL] = [:]
    private var asking = Set<String>()
    private static let defaultsPrefix = "browseArt."

    func load(_ subject: BrowseArtSubject) async {
        let tileKey = subject.key
        guard urls[tileKey] == nil, !asking.contains(tileKey), TMDBPosters.isEnabled else { return }
        if let saved = UserDefaults.standard.string(forKey: Self.defaultsPrefix + tileKey), let url = URL(string: saved) {
            urls[tileKey] = url
            return
        }
        guard let apiKey = TMDBPosters.apiKey else { return }
        asking.insert(tileKey)
        defer { asking.remove(tileKey) }
        let found: String?
        switch subject {
        case .brand(let b):
            found = await TMDBService.browseLogoURL(brandID: b.id, isStudio: b.isStudio, apiKey: apiKey)
        case .collection(let c):
            found = await TMDBService.browseBackdropURL(keywords: c.tmdbKeywords, apiKey: apiKey)
        }
        guard let found, let url = URL(string: found) else { return }
        UserDefaults.standard.set(found, forKey: Self.defaultsPrefix + tileKey)
        urls[tileKey] = url
    }
}

/// A Browse tile's face, the same on every AerioTV app: a gradient in one of eight tints picked
/// by name until art arrives; then a collection's backdrop under a dark fade so the name still
/// reads, or a studio's or network's logo (in white where it would otherwise not read). "This
/// season" sits top left in amber, a holiday's emoji top right, the name bottom left. A logo
/// hides the name, which the tile's button still speaks.
struct BrowseTileFace: View {
    let title: String
    let symbol: String?
    let note: String?
    let art: BrowseArtSubject?
    @ObservedObject private var store = BrowseArtStore.shared
    @State private var image: UIImage?

    #if os(tvOS)
    private static let corner: CGFloat = 20
    private static let inset: CGFloat = 20
    private static let tagSize: CGFloat = 16
    private static let emojiSize: CGFloat = 40
    private static let titleSize: CGFloat = 24
    private static let logoInset = (h: CGFloat(44), v: CGFloat(36))
    #else
    private static let corner: CGFloat = 12
    private static let inset: CGFloat = 10
    private static let tagSize: CGFloat = 10
    private static let emojiSize: CGFloat = 24
    private static let titleSize: CGFloat = 14
    private static let logoInset = (h: CGFloat(24), v: CGFloat(20))
    #endif

    var body: some View {
        let url = art.flatMap { store.urls[$0.key] }
        let shown = url == nil ? nil : image
        let logo = (art?.isLogo ?? false) ? shown : nil
        let backdrop = (art?.isLogo ?? false) ? nil : shown
        let hue = Self.color(BrowseTileHue.hues[BrowseTileHue.index(title)])
        ZStack {
            if let note {
                Text(note)
                    .font(.system(size: Self.tagSize, weight: .bold))
                    .foregroundStyle(Self.color(BrowseTileHue.seasonTag))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.45)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if let symbol {
                Text(symbol)
                    .font(.system(size: Self.emojiSize))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            if logo == nil {
                Text(title)
                    .font(.system(size: Self.titleSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .padding(Self.inset)
        .frame(maxWidth: .infinity)
        .frame(height: BrowseTileMetrics.height)
        .background {
            // Art never sizes the tile: it fills the frame the text set, and is clipped to it.
            ZStack {
                LinearGradient(colors: [hue, hue.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing)
                if let backdrop {
                    Image(uiImage: backdrop).resizable().scaledToFill()
                    LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.78)],
                                   startPoint: .top, endPoint: .bottom)
                }
                if let logo {
                    Image(uiImage: logo)
                        .renderingMode(BrowseArtParse.drawsWhite(key: art?.key ?? "") ? .template : .original)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, Self.logoInset.h)
                        .padding(.vertical, Self.logoInset.v)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .task(id: art?.key) {
            if let art { await store.load(art) }
        }
        .task(id: url) { await loadImage(url) }
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }

    private func loadImage(_ url: URL?) async {
        guard let url else { image = nil; return }
        if let cached = MSImageCache.shared.image(for: url) { image = cached; return }
        guard let data = await msFetchImageData(url: url, headers: [:]), let img = UIImage(data: data) else { return }
        MSImageCache.shared.store(img, for: url)
        image = img
    }
}

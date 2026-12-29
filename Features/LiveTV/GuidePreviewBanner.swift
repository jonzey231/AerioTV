import SwiftUI

#if os(tvOS)
// MARK: - Channel Preview banner

/// Live TV layout "Channel Preview" (Logan 2026-09-05): a banner above the
/// guide grid for the FOCUSED programme. Its text comes from the
/// `GuideProgram` the cell already holds, handed over synchronously on the
/// focus change, so the banner never waits on anything. Only the artwork and
/// the original air date arrive later, from one request; a miss leaves them
/// out.
/// Focused-programme state for the Channel Preview banner, lifted OUT of both
/// EPGGuideView's and ChannelListView's `@State` (Logan 2026-09-12 lag hunt).
///
/// Before: every focus move wrote `previewProgram` on EPGGuideView, which
/// re-evaluated the whole grid, and then forwarded the same value to
/// ChannelListView's `@State`, which re-evaluated ChannelListView AND the grid
/// inside it a second time. session11 measured that as 7 rows and 24 cells
/// re-evaluated 11 times per second while holding Down, with CADisplayLink
/// frames of 852 to 2035 ms. The banner is the only view that needs the
/// programme, so only the banner observes it now.
@MainActor
final class GuidePreviewState: ObservableObject {
    static let shared = GuidePreviewState()
    @Published private(set) var program: GuideProgram?
    @Published private(set) var channel: ChannelDisplayItem?
    /// Flips at most once per guide session (nothing focused -> something
    /// focused). The host's layout gate observes ONLY this, so a focus move
    /// between two programmes no longer re-renders the host.
    @Published private(set) var hasProgram = false

    /// Equal-value writes still notify every observer (memory:
    /// feedback_published_write_on_equal_value), so each field is guarded.
    func set(_ p: GuideProgram?, _ c: ChannelDisplayItem?) {
        if program?.id != p?.id { program = p }
        if channel?.id != c?.id { channel = c }
        if hasProgram != (p != nil) { hasProgram = (p != nil) }
    }
}

/// Thin observer so the banner re-renders on a focus move and its host does
/// not.
struct GuidePreviewBannerHost: View {
    @ObservedObject private var state = GuidePreviewState.shared
    let shortTimeFormatter: DateFormatter
    var onSelectDescription: (() -> Void)? = nil
    var onDescriptionFocusChange: ((Bool) -> Void)? = nil
    var focusRequest: Binding<Bool> = .constant(false)

    var body: some View {
        GuidePreviewBanner(program: state.program, channel: state.channel,
                           shortTimeFormatter: shortTimeFormatter,
                           onSelectDescription: onSelectDescription,
                           onDescriptionFocusChange: onDescriptionFocusChange,
                           focusRequest: focusRequest)
    }
}

/// Absolute (global-space) bottom edge of the banner's art slot.
///
/// The corner mini player's bottom edge is locked to it (Streamer parity).
/// It used to be a constant top padding that happened to line up with the
/// old fixed 360x203 art frame; since the slot takes its width from the
/// loaded image (b2fc738) and the banner itself shifts with the remote hint
/// strip and the tab bar, that constant no longer tracked anything. The slot
/// publishes its real bottom here and HomeView's tvOS mini positions itself
/// off it, so the two stay locked for landscape and portrait art and across
/// a resize after the image lands.
@MainActor
final class GuidePreviewArtAnchor: ObservableObject {
    static let shared = GuidePreviewArtAnchor()
    /// 0 means "not measured" (banner not on screen): the mini falls back to
    /// its old constant inset.
    @Published var bottomAbs: CGFloat = 0
    /// Banner instance that last reported. A clear from any other instance
    /// is ignored: a remounted banner reports before the old one's
    /// onDisappear lands, and that late clear used to zero the anchor for
    /// good (onGeometryChange only fires again when the value changes).
    private var owner: UUID?

    func report(_ value: CGFloat, owner id: UUID) {
        owner = id
        guard value > 0 else { return }
        // Equal-value writes still notify every observer (memory:
        // feedback_published_write_on_equal_value).
        let v = value.rounded()
        if bottomAbs != v { bottomAbs = v; debugLog("[ART-ANCHOR] report bottom=\(v)") }
    }

    func clear(owner id: UUID) {
        guard owner == id else { return }
        owner = nil
        if bottomAbs != 0 { bottomAbs = 0; debugLog("[ART-ANCHOR] cleared") }
    }

    /// The banner layout itself is gone (Live TV layout switched off
    /// "preview", or Live TV shown without a banner), so the mini must drop
    /// to its non-banner placement. The banner's own onDisappear no longer
    /// clears: a tab switch or rebuild only takes it off screen, and the mini
    /// keeps its vertical position while stashed on Settings.
    func clearLayoutGone() {
        owner = nil
        if bottomAbs != 0 { bottomAbs = 0; debugLog("[ART-ANCHOR] cleared (banner layout off)") }
    }
}

/// Reports whether the view it backs is in a window, so geometry from a
/// layout made before a page is on screen is not published.
private struct GuideWindowPresenceProbe: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        v.onChange = onChange
        return v
    }

    func updateUIView(_ v: ProbeView, context: Context) { v.onChange = onChange }

    final class ProbeView: UIView {
        var onChange: ((Bool) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onChange?(window != nil)
        }
    }
}

struct GuidePreviewBanner: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let program: GuideProgram?
    let channel: ChannelDisplayItem?
    let shortTimeFormatter: DateFormatter
    /// Click on the description opens Program Info (Logan 2026-09-05).
    var onSelectDescription: (() -> Void)? = nil
    /// Focus on the description, for the host's Down-to-first-pill redirect.
    var onDescriptionFocusChange: ((Bool) -> Void)? = nil
    /// Host sets true to put focus on the description; reset here.
    var focusRequest: Binding<Bool> = .constant(false)

    @FocusState private var descriptionFocused: Bool
    @ObservedObject private var artCache = GuidePreviewArtCache.shared
    @EnvironmentObject private var nowPlaying: NowPlayingManager
    @KeyedAppStorage(epgBadgesVisibleKey) private var showEpgBadges = true
    /// Identity for GuidePreviewArtAnchor ownership.
    @State private var anchorOwner = UUID()
    /// The program focus has rested on long enough for art lookups to
    /// start. Resolving art on every focus change started a Dispatcharr
    /// program-detail request for every row scrolled past, and each answer
    /// re-rendered the banner while the user was still moving (JCBird1012,
    /// 2026-11-05). The text still updates at once; until a program settles
    /// the slot shows only art this session already resolved.
    @State private var artSettledID: String?
    /// How long focus must rest on a program before its art is resolved.
    private static let artSettleNanos: UInt64 = 120_000_000
    /// Last measured art bottom, re-published on appear: the anchor may have
    /// been cleared (layout toggled off and back on) while the geometry is
    /// unchanged, so onGeometryChange never fires again.
    @State private var lastArtBottom: CGFloat = 0
    /// The banner is in a window (GuideWindowPresenceProbe).
    @State private var onScreen = false
    /// Entered a window and no layout has published since.
    @State private var anchorEntryPending = false
    /// The corner mini player (410 wide, 40 from the trailing edge) sits
    /// over the banner's right end; the copy stops short of it.
    ///
    /// The mini can also be a one-tile Multiview left over from Exit
    /// Multiview: that collapse keeps the audio tile without re-seeding
    /// NowPlaying's item, so `isActive` is false while the mini is on screen
    /// and the copy ran under it (Logan 2026-10-11; same root cause as
    /// 825c86f's Menu fix). HomeView draws the mini for exactly
    /// `mode == .multiview && tiles == 1 && isMinimized`, so read the same
    /// state. Unobserved reads on purpose: `isMinimized` (observed) is what
    /// flips when the mini appears, and observing MultiviewStore here would
    /// re-render the banner on every tile publish.
    private var trailingReserve: CGFloat {
        guard nowPlaying.isMinimized else { return 0 }
        let oneTileMultiview = PlayerSession.shared.mode == .multiview
            && MultiviewStore.shared.tiles.count == 1
        return (nowPlaying.isActive || oneTileMultiview) ? 422 : 0
    }

    /// 260 (was 212): a reserved second title line plus the channel line
    /// under it (2026-10-12, Android parity: long Teamarr titles were cut
    /// off beside the channel name). Fixed, not content-sized, so stepping
    /// between programs never moves the mini player or the guide.
    static let height: CGFloat = 260
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.aerioSubtextScale) private var subtextScale

    /// Art slot at the current Text Size (same scale ProgramArtSlot applies
    /// to itself); the banner's own height has to clear it.
    private var artSlot: ProgramArtSlotMetrics {
        ProgramArtSlotMetrics.slot.scaled(textScale)
    }

    /// Banner height: the copy's mixed text growth, but never less than the
    /// art plus the 8pt bottom padding (plus 1pt for the rounding the
    /// designed 203 + 8 vs 212 already carried), so large Text Size cannot
    /// clip the art or push it under the guide.
    private var bannerHeight: CGFloat {
        max(TextScale.growMixed(Self.height, textScale, subtext: subtextScale),
            artSlot.height + 9)
    }

    var body: some View {
        // Bottom-aligned: logo, copy and the corner mini share one baseline
        // (Logan 2026-09-05).
        // 44 between logo and copy: the copy's focus frame must not overlap
        // the nav circles above (a 1pt overlap made Up from the description
        // pick Search over the Live TV pill, trace 2026-09-05 13:09).
        HStack(alignment: .bottom, spacing: 44) {
            // Programme art where the channel logo used to be (Logan
            // 2026-09-05); the channel name stays underneath, the logo is
            // the fallback until art lands or when there is none.
            // No fixed width: portrait art narrows its own slot (see
            // GuidePreviewArtSlot) and the copy takes the freed width.
            leadingBlock
                // The mini player's bottom edge rides this (see
                // GuidePreviewArtAnchor); the reading is live, so a slot
                // that resizes when the image lands moves the mini too.
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { maxY in
                    lastArtBottom = maxY
                    anchorEntryPending = false
                    if onScreen { GuidePreviewArtAnchor.shared.report(maxY, owner: anchorOwner) }
                }
                .onAppear {
                    if onScreen { GuidePreviewArtAnchor.shared.report(lastArtBottom, owner: anchorOwner) }
                }
                // Only a banner on screen moves the anchor. A TabView page is
                // first laid out at the full window size before it is put in
                // the window, and that layout's art bottom (237 on a 1080p TV)
                // used to be published ahead of the real one (394; tvOS
                // simulator 2026-11-13).
                .background(GuideWindowPresenceProbe { inWindow in
                    onScreen = inWindow
                    guard inWindow else { return }
                    // The layout in the window publishes itself. When it is
                    // the same as the one before (no geometry change), the
                    // last reading is the on-screen one: publish it.
                    anchorEntryPending = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        guard anchorEntryPending, onScreen else { return }
                        anchorEntryPending = false
                        GuidePreviewArtAnchor.shared.report(lastArtBottom, owner: anchorOwner)
                    }
                })
            if let program {
                copy(for: program)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, trailingReserve)
            } else {
                Text("Select a program")
                    .scaledFont(.system(size: 26, weight: .medium).subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // 40pt each side: the logo sits as far from the left edge as the
        // mini does from the right (Logan 2026-09-05).
        .padding(.horizontal, 40)
        .padding(.bottom, 8)
        // Grows with Settings > Appearance > Text Size so the copy is not clipped.
        .frame(height: bannerHeight)
        .frame(maxWidth: .infinity)
        .background(Color.appBackground)
        .clipped()
        // Consumed here, not on the description button: a programme with no
        // description would otherwise leave the host's flag latched true.
        .onChange(of: focusRequest.wrappedValue) { _, wanted in
            guard wanted else { return }
            focusRequest.wrappedValue = false
            guard let program, !program.description.isEmpty else { return }
            // A beat: written in the same pass as the requesting catcher
            // taking focus, the write was dropped.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                descriptionFocused = true
            }
        }
    }

    /// Art for the slot: the full lookup (which may start network requests)
    /// only once focus has settled on the program, otherwise art already in
    /// the session cache, otherwise the empty pending slot.
    private var artState: GuidePreviewArtCache.ArtState {
        guard let program else { return .pending }
        if artSettledID == program.id { return artCache.state(for: program) }
        return artCache.cachedArt(title: program.title, programID: program.programID)
            .map(GuidePreviewArtCache.ArtState.art) ?? .pending
    }

    private var leadingBlock: some View {
        VStack(spacing: 8) {
            switch artState {
            case .art(let url):
                // Shared slot: height-locked, width from the art's own
                // aspect, same as the Program Info sheet (Logan 2026-09-15).
                // The banner is a flat full-width strip on the app
                // background, not a rounded card, so it rounds at the small
                // `guideRadius` - and only when "Rounded corners in Guide
                // view" is on, since the banner is part of the guide (Logan
                // 2026-09-16). Toggle off, the art is square as before.
                ProgramArtSlot(url: url,
                               containerRadius: LogoCorners.guideRadius,
                               usesGuideCorners: true)
                    .id(url)
            case .none:
                // Every source came back empty (static team channels and the
                // like): the channel logo stands in (Logan 2026-09-05).
                if let channel, channel.logoURL != nil {
                    CachedLogoImage(url: channel.logoURL,
                                    width: TextScale.grow(270, textScale),
                                    height: TextScale.grow(152, textScale))
                        .frame(width: artSlot.maxWidth, height: artSlot.height)
                } else {
                    ProgramArtSlot(url: nil, containerRadius: 0)
                }
            case .pending:
                // No placeholder while a lookup is open: the channel logo
                // flashed before every programme logo while stepping through
                // channels. Empty space keeps the copy from shifting.
                ProgramArtSlot(url: nil, containerRadius: 0)
            }
        }
        // Restarts on every program change, so a fast scroll cancels each
        // wait before it ends and only the program focus stops on resolves.
        .task(id: program?.id) {
            guard let id = program?.id, artSettledID != id else { return }
            try? await Task.sleep(nanoseconds: Self.artSettleNanos)
            guard !Task.isCancelled else { return }
            artSettledID = id
        }
    }

    private func copy(for program: GuideProgram) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Title wraps to two lines; the channel name sits on its own
            // line under it (it used to share the title's line, and both
            // truncated on long sports titles).
            Text(program.title)
                .scaledFont(.system(size: 36, weight: .bold))
                .foregroundColor(.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let channel {
                Text(channel.name)
                    .scaledFont(.system(size: 22, weight: .semibold))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let sub = program.subTitle,
               !EPGText.subtitleIsRedundant(sub, title: program.title, description: program.description) {
                Text(sub)
                    .scaledFont(.system(size: 22, weight: .medium).subtext())
                    .italic()
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Text("\(shortTimeFormatter.string(from: program.start)) - \(shortTimeFormatter.string(from: program.end))")
                if let left = remainingLabel(program) {
                    Text("·").foregroundColor(Color.contrastText(.textTertiary))
                    Text(left)
                }
                // Season/episode sits after the time-left text and before the
                // LIVE / NEW badges (Logan 2026-09-17), plain text in the same
                // small style as the time, only when the feed carries numbers.
                if let se = seasonEpisodeLabel(season: program.season, episode: program.episode) {
                    Text("·").foregroundColor(Color.contrastText(.textTertiary))
                    Text(se)
                }
                if let aired = artCache.cachedFirstAired(programID: program.programID) {
                    Text("·").foregroundColor(Color.contrastText(.textTertiary))
                    // Truncates before the time and badges when large text
                    // or the mini player leaves the row too narrow.
                    Text(firstAiredLabel(aired)).layoutPriority(-1)
                }
                if showEpgBadges {
                    EPGFlagsRow(isLiveBroadcast: program.isLiveBroadcast, isNew: program.isNew,
                                isPremiere: program.isPremiere, isFinale: program.isFinale,
                                isRepeat: program.isRepeat, compact: false)
                }
            }
            .lineLimit(1)
            .scaledFont(.system(size: 20, weight: .medium).subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
            if !program.description.isEmpty {
                Button {
                    onSelectDescription?()
                } label: {
                    Text(program.description)
                        .scaledFont(.system(size: 23).subtext())
                        .foregroundColor(Color.contrastText(.textPrimary.opacity(0.85)))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(BannerTextButtonStyle())
                .focused($descriptionFocused)
                .onChange(of: descriptionFocused) { _, f in onDescriptionFocusChange?(f) }
            }
        }
    }

    /// A bare year needs no label; a full date would read as the airing's.
    private func firstAiredLabel(_ aired: ProgramFirstAired) -> String {
        switch aired {
        case .day: return "First aired \(aired.value)"
        case .year: return aired.value
        }
    }

    private func remainingLabel(_ p: GuideProgram) -> String? {
        let now = Date()
        guard p.start <= now, now < p.end else { return nil }
        let left = max(1, Int(p.end.timeIntervalSince(now) / 60))
        return left >= 60 ? "\(left / 60) h \(left % 60) min left" : "\(left) min left"
    }
}

/// Focusable description: a faint platter on focus, no system halo, no
/// scale (the banner must not move while stepping channels).
private struct BannerTextButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused
    func makeBody(configuration: Configuration) -> some View {
        // Tight vertical inset: a 12pt platter spilled over the time row
        // above and the pills below (Logan 2026-09-05).
        configuration.label
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isFocused ? Color.white.opacity(0.08) : Color.clear)
            )
            .padding(.horizontal, -12)
            .padding(.vertical, -4)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Art cache

/// TMDB landscape art per programme title, in memory for the session. A
/// title is looked up once; until it lands (or misses) the banner shows no
/// art. Also keeps the original air date that arrives with Dispatcharr's art.
/// Nothing here ever blocks the banner's text.
@MainActor
final class GuidePreviewArtCache: ObservableObject {
    static let shared = GuidePreviewArtCache()
    @Published private(set) var version = 0
    private var entries: [String: URL?] = [:]
    private var inFlight: Set<String> = []

    enum ArtState: Equatable {
        case art(URL)
        /// A lookup is still open: draw nothing.
        case pending
        /// Every source answered and none had art: draw the channel logo.
        case none
    }

    /// Feed art first (instant), then the Dispatcharr programme detail
    /// (the icon Program Info shows; the bulk grid strips it), then TMDB.
    func state(for program: GuideProgram) -> ArtState {
        state(title: program.title, category: program.category,
              programID: program.programID, posterURL: program.posterURL,
              start: program.start, channelID: program.channelID)
    }

    /// Same order for callers without a GuideProgram (the Record sheet).
    func state(title: String, category: String, programID: Int?, posterURL: String? = nil,
               start: Date? = nil, channelID: String? = nil) -> ArtState {
        // Android parity (2026-10-12): detail icon (stale ids re-resolved),
        // then the feed icon, then TMDB ONLY when detail answered with no
        // art and there is no feed icon. A pending or failed detail lookup
        // never shows TMDB (a title match put a movie poster on a game).
        let feed: URL? = posterURL.flatMap { URL(string: $0) }.flatMap { $0.scheme != nil ? $0 : nil }
        if let pid = programID {
            switch detailEntries[pid] {
            case .some(.some(let u)): return .art(u)
            case .some(.none):
                if let feed { return .art(feed) }   // detail had no icon
            case .none:
                let failedRecently = detailFailedAt[pid].map { Date().timeIntervalSince($0) < Self.retryAfter } ?? false
                let open = !failedRecently && fetchDetail(pid: pid, title: title, start: start, channelID: channelID)
                if let feed { return .art(feed) }   // feed icon while resolving
                if open { return .pending }
                // No Dispatcharr server: no detail exists, TMDB below.
                if failedRecently { return .none }
            }
        } else if let feed {
            return .art(feed)
        }
        let key = LibraryMatcher.cleanTitle(title)
        guard TMDBPosters.isEnabled, !key.isEmpty else { return .none }
        if let cached = entries[key] { return cached.map(ArtState.art) ?? .none }
        if let failedAt = failedAt[key], Date().timeIntervalSince(failedAt) < Self.retryAfter { return .none }
        _ = url(title: title, category: category)
        return .pending
    }

    /// Art this session already resolved for a program, with no lookup
    /// started: the Dispatcharr detail icon, then a cached TMDB poster.
    /// Search rows use it (Android cachedPreviewArt, 999e4c82) so typing
    /// never fans out network requests.
    func cachedArt(title: String, programID: Int?) -> URL? {
        if let pid = programID, case .some(.some(let u)) = detailEntries[pid] { return u }
        let key = LibraryMatcher.cleanTitle(title)
        if !key.isEmpty, case .some(.some(let u)) = entries[key] { return u }
        return nil
    }

    /// Original air date this session already loaded for a program; starts
    /// no lookup. The bulk guide grid leaves it out, so it is kept from the
    /// same detail response that carries the art.
    func cachedFirstAired(programID: Int?) -> ProgramFirstAired? {
        programID.flatMap { firstAiredEntries[$0] }
    }

    private var firstAiredEntries: [Int: ProgramFirstAired] = [:]
    private var detailEntries: [Int: URL?] = [:]
    private var detailInFlight: Set<Int> = []
    /// Detail lookups that failed or 404ed without a match: not a cached
    /// miss, just paused (the next EPG refresh brings fresh ids).
    private var detailFailedAt: [Int: Date] = [:]

    /// Returns true when a lookup is open for `pid` (started now or earlier).
    @discardableResult
    private func fetchDetail(pid: Int, title: String, start: Date?, channelID: String?) -> Bool {
        if detailInFlight.contains(pid) { return true }
        guard let server = ChannelStore.shared.activeServer, server.type == .dispatcharrAPI else {
            detailEntries[pid] = .some(nil)
            return false
        }
        detailInFlight.insert(pid)
        debugLog("[PREVIEW-ART] detail lookup start pid=\(pid) \(title)")
        let baseURL = server.effectiveBaseURL
        let api = DispatcharrAPI(baseURL: baseURL,
                                 auth: .apiKey(server.effectiveApiKey),
                                 userAgent: server.effectiveUserAgent,
                                 authMode: server.dispatcharrHeaderMode,
                                 serverID: server.id,
                                 savedUsername: server.dispatcharrCredentialType == .usernamePassword
                                     ? server.username : nil)
        Task { @MainActor in
            // A 404 (stale Teamarr id) is re-resolved by start time; a
            // failure is NOT cached as a miss (it used to pin "no icon"
            // for the session), only paused for retryAfter.
            switch await DispatcharrProgramDetailResolver.load(
                api: api, programID: pid, start: start, channelID: channelID, title: title) {
            case .found(let detail, let raw):
                firstAiredEntries[pid] = detail?.firstAired
                let found = raw.flatMap { VODService.resolveImageURL($0, base: baseURL, size: "w780") }
                detailEntries[pid] = .some(found)
                detailFailedAt[pid] = nil
                debugLog("[PREVIEW-ART] \(title): Dispatcharr detail \(found == nil ? "no icon" : "icon")")
            case .notFound:
                detailFailedAt[pid] = Date()
            case .failed:
                detailFailedAt[pid] = Date()
            }
            detailInFlight.remove(pid)
            version += 1
        }
        return true
    }

    /// Failed TMDB lookups (transport, 429) by title: retried after a pause
    /// rather than on the very next render, which the failure's own
    /// `version` bump would otherwise trigger in a loop.
    private var failedAt: [String: Date] = [:]
    private static let retryAfter: TimeInterval = 60

    func url(title: String, category: String) -> URL? {
        let key = LibraryMatcher.cleanTitle(title)
        guard !key.isEmpty else { return nil }
        if let cached = entries[key] { return cached }
        guard TMDBPosters.isEnabled, let apiKey = TMDBPosters.apiKey, !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        let isMovie = category.lowercased().contains("movie") || category.lowercased().contains("film")
        Task { @MainActor in
            let entry = await TMDBService.lookupArt(title: title, isMovie: isMovie, apiKey: apiKey)
            var found: URL? = nil
            if let b = entry?.backdrop, !b.isEmpty { found = TMDBService.imageURL(path: b, size: "w780") }
            else if let p = entry?.poster, !p.isEmpty { found = TMDBService.imageURL(path: p, size: "w500") }
            if entry == nil {
                // Transport failure or 429: not pinned as a miss for the
                // session, but not retried for a minute either.
                failedAt[key] = Date()
                debugLog("[PREVIEW-ART] \(title): lookup failed (retry in \(Int(Self.retryAfter)) s)")
            } else {
                failedAt[key] = nil
                entries[key] = found
                debugLog("[PREVIEW-ART] \(title): \(found == nil ? "no art on TMDB" : "art") id=\(entry?.tmdbID ?? "")")
            }
            inFlight.remove(key)
            version += 1
        }
        return nil
    }
}
#endif

/// Portrait cutoff for the Movies hero art. The Live TV banner no longer
/// uses it: its art goes through the fit-to-box ProgramArtSlot below.
enum GuidePreviewPortraitArt {
    /// Width/height below which art counts as a portrait poster. Near-square
    /// art (sports matchup logos ~0.96) keeps the full cropped 16:9 slot.
    static let maxAspect: CGFloat = 0.8
}

/// ONE definition of the program-art slot, shared by the Live TV guide
/// preview banner (tvOS hero) and the Program Info sheet (long press, all
/// platforms).
///
/// Logan 2026-09-15 (rev 2): art KEEPS ITS OWN SHAPE. The earlier fixed box
/// was rejected: a 2:3 poster shrank to fit a landscape box (and a square one
/// on iOS), so posters read tiny next to landscape title cards. The slot is
/// now HEIGHT-LOCKED and the width follows the image aspect, so landscape art
/// renders landscape, portrait renders portrait, at the same height on both
/// surfaces. Nothing is cropped, nothing is letterboxed: the drawn box IS the
/// image shape, so the surrounding surface simply shows through.
///
/// Width is clamped to a 16:9 maximum so an ultra-wide banner cannot push the
/// copy out, and to a minimum so a freak sliver of art still reads. The 16:9
/// maximum is also what the slot RESERVES before the aspect is known, so the
/// slot never collapses and the copy column does not jump; AuthPosterImage
/// reports the decoded size (synchronously on a cache hit, so revisits do not
/// pop at all), and only then does the width settle. Height never changes, so
/// GuidePreviewArtAnchor's maxY, and the corner mini player riding it, are
/// stable throughout.
///
/// This supersedes both the fill-and-crop slot with its portrait escape hatch
/// (GuidePreviewPortraitArt.maxAspect, still used by the Movies hero) and the
/// fit-inside-a-fixed-box slot.
struct ProgramArtSlotMetrics {
    /// Locked height: the two surfaces match because they share this.
    let height: CGFloat
    /// 16:9 width, also the pre-load reservation.
    let maxWidth: CGFloat
    /// Floor for very tall art.
    let minWidth: CGFloat
    let cornerRadius: CGFloat

    init(height: CGFloat, cornerRadius: CGFloat) {
        self.height = height.rounded()
        self.maxWidth = (height * 16.0 / 9.0).rounded()
        self.minWidth = (height * 0.5).rounded()
        self.cornerRadius = cornerRadius
    }

    /// The same slot at the app-wide Text Size (Settings > Appearance).
    /// Logan 2026-09-15: the shipped sizes stay the DEFAULT, and users who
    /// want larger art raise Text Size, so the slot rides the SAME scale the
    /// type does. `TextScale.grow` is the app's one metric multiplier, so
    /// art only ever grows (85% text keeps the designed layout) and there is
    /// no second setting or duplicated factor. maxWidth and minWidth follow
    /// from the height, so true aspect and the portrait floor are preserved.
    func scaled(_ scale: CGFloat) -> ProgramArtSlotMetrics {
        guard scale > 1 else { return self }
        return ProgramArtSlotMetrics(height: TextScale.grow(height, scale),
                                     cornerRadius: TextScale.grow(cornerRadius, scale))
    }

    /// Width for a given width/height aspect, clamped.
    func width(for aspect: CGFloat?) -> CGFloat {
        guard let aspect, aspect.isFinite, aspect > 0 else { return maxWidth }
        return min(maxWidth, max(minWidth, (height * aspect).rounded()))
    }

    #if os(tvOS)
    /// The banner's long-standing 203pt art height (the banner is 212 tall);
    /// 16:9 caps the width at 361, near the old 360 box.
    static let slot = ProgramArtSlotMetrics(height: 203, cornerRadius: 12)
    #else
    /// Phone/iPad sheet.
    static let slot = ProgramArtSlotMetrics(height: 130, cornerRadius: 10)
    /// The compact phone card, where the art sits beside the copy in a row.
    static let compactSlot = ProgramArtSlotMetrics(height: 104, cornerRadius: 10)
    #endif
}

/// Height-locked, aspect-shaped program artwork. Reserves the 16:9 width even
/// when there is no art, so nothing shifts.
struct ProgramArtSlot: View {
    let url: URL?
    var headers: [String: String] = [:]
    var metrics: ProgramArtSlotMetrics = ProgramArtSlotMetrics.slot
    var maxPixel: CGFloat = 800
    /// Corner radius of the CARD this art sits in. Honored when Settings >
    /// Appearance > "Rounded corners on logos and artwork" is on, zeroed
    /// when it is off. Defaults to the slot's own designed radius so a
    /// caller inside a card of the same shape needs no argument; pass 0 for
    /// a container with no rounding (the tvOS guide preview strip). See
    /// `LogoCorners`.
    var containerRadius: CGFloat? = nil
    /// GUIDE surfaces: clip on Settings > Appearance > "Rounded corners in
    /// Guide view" instead of the List one (Logan 2026-09-16). The guide's
    /// program artwork - the preview banner's art, and Program Info when it
    /// was opened FROM the guide - rides the guide toggle; the same sheet
    /// reached from the Live TV list, the in-player info card, the channel
    /// picker and the multiview row stay on the List toggle. Same radius
    /// rule either way (`LogoCorners.radius`, tile test plus 25% cap).
    var usesGuideCorners: Bool = false
    /// Kept for callers that want the real bitmap size; the slot uses it
    /// itself to settle its width.
    var onImageLoaded: ((CGSize) -> Void)? = nil

    /// nil until the bitmap reports its size: width stays at the 16:9 reserve.
    @State private var aspect: CGFloat? = nil
    /// App-wide Text Size: the slot grows with it (see `scaled(_:)`).
    @Environment(\.aerioTextScale) private var textScale
    /// Settings > Appearance > "Rounded corners in List view".
    @Environment(\.aerioRoundedLogoCorners) private var roundedCorners
    /// Settings > Appearance > "Rounded corners in Guide view".
    @Environment(\.aerioRoundedGuideCorners) private var roundedGuideCorners

    /// Whichever of the two Appearance toggles governs this surface.
    private var cornersEnabled: Bool {
        usesGuideCorners ? roundedGuideCorners : roundedCorners
    }

    /// The slot's metrics at the current Text Size. Every frame below uses
    /// these, so height, 16:9 reserve and portrait floor scale together.
    private var m: ProgramArtSlotMetrics { metrics.scaled(textScale) }

    private var width: CGFloat { m.width(for: url == nil ? nil : aspect) }

    /// The radius actually drawn: the container's (Text-Size-scaled like the
    /// rest of the slot when it falls back to the slot's own), or 0 when the
    /// Appearance toggle is off.
    private var cornerRadius: CGFloat {
        // The slot already sizes itself to the art's true aspect, so its own
        // box IS the art's bounds; the cap still guards very short art.
        LogoCorners.radius(container: containerRadius ?? m.cornerRadius,
                           imageShorterSide: min(width, m.height),
                           // The slot draws through AuthPosterImage and never
                           // sees the bitmap, so it reads the shared verdict
                           // cache; unknown program art counts as a tile,
                           // since it is opaque photography.
                           isTile: LogoTileTest.cachedVerdict(for: url) ?? true,
                           enabled: cornersEnabled)
    }

    var body: some View {
        Color.clear
            .frame(width: width, height: m.height)
            .overlay {
                if let url {
                    AuthPosterImage(url: url,
                                    headers: headers,
                                    onImageLoaded: { size in
                                        if size.width > 0, size.height > 0 {
                                            let a = size.width / size.height
                                            if aspect != a { aspect = a }
                                        }
                                        onImageLoaded?(size)
                                    },
                                    placeholder: .clear,
                                    maxPixel: maxPixel)
                        // FIT, never fill: aspect preserved, nothing cropped.
                        // Once the aspect is known the box already matches it,
                        // so there is nothing left over to letterbox.
                        .aspectRatio(contentMode: .fit)
                        .frame(width: width, height: m.height)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius,
                                                    style: .continuous))
                        .id(url)
                }
            }
            .clipped()
            // A new image re-reserves rather than keeping the old shape.
            .onChange(of: url) { _, _ in aspect = nil }
    }
}

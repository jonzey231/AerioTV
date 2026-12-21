import SwiftUI

// The top of every movie and show page: the playlist's own pages, the media server's page and the
// request page all fill in the same parts, so every title page looks alike. A part that is empty
// is not drawn. Ported from the Android app (feature/detail/*).

/// The icon each action draws, on the phone and in the TV menu.
enum DetailIcon {
    case watchlistAdd, watchlistOn, trailer, startOver, request, version, info, remove, episodes

    var systemImage: String {
        switch self {
        case .watchlistAdd: return "plus"
        case .watchlistOn: return "checkmark"
        case .trailer: return "play.circle"
        case .startOver: return "arrow.counterclockwise"
        case .request: return "arrow.down.circle"
        case .version: return "slider.horizontal.3"
        case .info: return "info.circle"
        case .remove: return "xmark"
        case .episodes: return "tv"
        }
    }
}

/// A play button. `label` always says where it plays from. `progress` (0 to 1) draws a bar under a resume.
struct DetailPlay {
    let label: String
    var detail: String? = nil
    var progress: Double? = nil
    let action: () -> Void
}

/// Anything else the page offers. On TV, `tvRow` keeps it beside the play buttons; everything else
/// goes in the More menu. `accent` tints it as the thing to notice (a request).
struct DetailAction {
    let label: String
    let icon: DetailIcon
    var danger = false
    var accent = false
    var tvRow = false
    let action: () -> Void
}

/// Art for a title page: a playlist image (with the playlist server's headers) or a media server one.
struct DetailArt: Equatable {
    let url: URL
    var headers: [String: String] = [:]
    var fromPlaylist = false

    init?(url: URL?, headers: [String: String] = [:], fromPlaylist: Bool = false) {
        guard let url else { return nil }
        self.url = url
        self.headers = headers
        self.fromPlaylist = fromPlaylist
    }

    @MainActor @ViewBuilder func image(maxPixel: CGFloat = 1024) -> some View {
        if fromPlaylist {
            AuthPosterImage(url: url, headers: headers, placeholder: .cardBackground, maxPixel: maxPixel)
                .aspectRatio(contentMode: .fill)
        } else {
            MSRemoteImage(url: url, headers: headers)
        }
    }
}

// MARK: - Badges

/// The fill and ink of one badge, readable on the dark and the light theme.
struct BadgeTone {
    let fill: Color
    let ink: Color

    private enum Kind { case rating, available, playlist, request, requested, downloading, other }

    private static func rgb(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    private static func kind(_ text: String) -> Kind {
        if text == DetailCopy.request || text.hasPrefix("Not on") { return .request }
        if text == "Requested" { return .requested }
        if text.hasPrefix("Downloading") { return .downloading }
        if text == SourceBadge.playlist { return .playlist }
        if SourceBadge.namesServer(text) { return .available }
        return .other
    }

    /// Dark theme: a tint of the poster badge's color with a pale ink. Light theme: the same tint
    /// with a deep ink, since the pale ones do not read on white.
    private static func of(_ kind: Kind) -> BadgeTone {
        let (hue, dark, light): (UInt32, UInt32, UInt32)
        switch kind {
        case .rating: (hue, dark, light) = (0xFFA502, 0xFFC24D, 0x7A4C00)
        case .available: (hue, dark, light) = (0x22A861, 0x5BE39A, 0x14653A)
        case .playlist: (hue, dark, light) = (0x0FB5AE, 0x5FE0D9, 0x0B6662)
        case .request: (hue, dark, light) = (0x3B9BFF, 0x8CC4FF, 0x1B5BA8)
        case .requested: (hue, dark, light) = (0xFFB020, 0xFFC24D, 0x7A4C00)
        case .downloading: (hue, dark, light) = (0x8B5CF6, 0xC4B0FF, 0x5530B0)
        case .other:
            return BadgeTone(fill: Color.textPrimary.opacity(0.12), ink: .textPrimary)
        }
        let h = rgb(hue)
        return BadgeTone(fill: ThemeManager.resolve(dark: h.opacity(0.2), light: h.opacity(0.16)),
                         ink: ThemeManager.resolve(dark: rgb(dark), light: rgb(light)))
    }

    static func badge(_ text: String) -> BadgeTone { of(kind(text)) }
    static var rating: BadgeTone { of(.rating) }
    /// The request blue, for the Request button and the Get on Plex action.
    static var request: BadgeTone { of(.request) }
    /// A request on its way: purple while it downloads, amber while it waits.
    static func status(downloading: Bool) -> BadgeTone { of(downloading ? .downloading : .requested) }
}

/// The rating chip and the badges: where it plays from, then any request status. `large` is the TV
/// size. Nothing is drawn when there is nothing to say.
struct DetailBadgeRow: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    var rating: String? = nil
    var ratingLabel: String? = nil
    let badges: [String]
    var large = false

    init(rating: String? = nil, ratingLabel: String? = nil, badges: [String], large: Bool = false) {
        self.rating = rating
        self.ratingLabel = ratingLabel
        self.badges = badges
        #if os(tvOS)
        self.large = true
        #else
        self.large = large
        #endif
    }

    private var size: CGFloat { large ? 20 : 12 }

    var body: some View {
        if (rating?.isEmpty ?? true) && badges.isEmpty {
            EmptyView()
        } else {
            CategoryPillsLayout(spacing: large ? 10 : 6) {
                if let rating, !rating.isEmpty {
                    let t = BadgeTone.rating
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill").scaledFont(.system(size: size - 2, weight: .bold))
                        Text([ratingLabel, rating].compactMap { $0 }.joined(separator: " "))
                            .scaledFont(.system(size: size, weight: .bold))
                    }
                    .lineLimit(1)
                    .foregroundStyle(t.ink)
                    .padding(.horizontal, large ? 14 : 8)
                    .padding(.vertical, large ? 5 : 3)
                    .background(t.fill, in: RoundedRectangle(cornerRadius: large ? 10 : 6, style: .continuous))
                }
                ForEach(badges, id: \.self) { text in
                    let t = BadgeTone.badge(text)
                    Text(text)
                        .scaledFont(.system(size: size, weight: .bold))
                        .lineLimit(1)
                        .foregroundStyle(t.ink)
                        .padding(.horizontal, large ? 14 : 8)
                        .padding(.vertical, large ? 5 : 3)
                        .background(t.fill, in: RoundedRectangle(cornerRadius: large ? 10 : 6, style: .continuous))
                }
            }
        }
    }

    /// The ink a badge is drawn in, for a poster or tile that shows the same name.
    static func hue(_ text: String) -> Color { BadgeTone.badge(text).ink }
}

// MARK: - Phone

#if os(iOS)
private let heroHeight: CGFloat = 300
private let posterWidth: CGFloat = 116
private let posterOverlap: CGFloat = 84

/// The backdrop, the poster overlapping its bottom edge, and beside the poster the title, the facts
/// line and the badges. A missing backdrop falls back to the poster.
struct DetailPhoneHero: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let backdrop: DetailArt?
    let poster: DetailArt?
    let title: String
    let meta: [String]
    let rating: String?
    let ratingLabel: String?
    let badges: [String]

    var body: some View {
        ZStack(alignment: .topLeading) {
            GeometryReader { geo in
                Group {
                    if let art = backdrop ?? poster {
                        art.image(maxPixel: 1600)
                    } else {
                        Color.cardBackground
                    }
                }
                .frame(width: geo.size.width, height: heroHeight)
                .clipped()
            }
            .frame(height: heroHeight)
            .overlay(
                LinearGradient(stops: [
                    .init(color: Color.appBackground.opacity(0.35), location: 0),
                    .init(color: .clear, location: 0.3),
                    .init(color: .clear, location: 0.5),
                    .init(color: Color.appBackground, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            )
            HStack(alignment: .bottom, spacing: 16) {
                ZStack {
                    Color.cardBackground
                    poster?.image(maxPixel: 600)
                }
                .frame(width: posterWidth, height: posterWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.textPrimary.opacity(0.12), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .scaledFont(.system(size: 24, weight: .bold))
                        .foregroundColor(.textPrimary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if !meta.isEmpty {
                        Text(meta.joined(separator: "  ·  "))
                            .scaledFont(.system(size: 13).subtext())
                            .foregroundColor(Color.contrastText(.textSecondary))
                            .lineLimit(2)
                    }
                    DetailBadgeRow(rating: rating, ratingLabel: ratingLabel, badges: badges)
                }
                .padding(.bottom, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, heroHeight - posterOverlap)
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The hero, then the play buttons (or, with nothing to play, the big Request button), where a
/// request stands, and the round actions.
struct DetailPhoneHeader: View {
    let backdrop: DetailArt?
    let poster: DetailArt?
    let title: String
    let meta: [String]
    let rating: String?
    let ratingLabel: String?
    let badges: [String]
    let plays: [DetailPlay]
    let status: DetailStatus?
    let actions: [DetailAction]
    var request: DetailAction? = nil
    var requestHint: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            DetailPhoneHero(backdrop: backdrop, poster: poster, title: title, meta: meta,
                            rating: rating, ratingLabel: ratingLabel, badges: badges)
            if !plays.isEmpty {
                DetailPlayButtons(plays: plays)
            } else if let request {
                DetailRequestButton(label: request.label, hint: requestHint, action: request.action)
            }
            if let status { DetailStatusCard(status: status) }
            DetailActionRow(actions: actions)
        }
    }
}

/// One button per place the title plays from. The first is the big filled one; a resume draws its
/// progress along the bottom edge.
struct DetailPlayButtons: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let plays: [DetailPlay]

    var body: some View {
        VStack(spacing: 10) {
            ForEach(Array(plays.enumerated()), id: \.offset) { index, play in
                let main = index == 0
                Button(action: play.action) {
                    HStack(spacing: 10) {
                        Image(systemName: "play.fill")
                            .scaledFont(.system(size: main ? 19 : 17, weight: .semibold))
                        Text(play.label)
                            .scaledFont(.system(size: main ? 16 : 15, weight: main ? .bold : .medium))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        if let detail = play.detail {
                            Text("· \(detail)")
                                .scaledFont(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundColor(main ? .appBackground : .textPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: main ? 56 : 48)
                    .background(main ? Color.accentPrimary : Color.textPrimary.opacity(0.08))
                    .overlay(alignment: .bottomLeading) {
                        if let p = play.progress {
                            GeometryReader { g in
                                Rectangle()
                                    .fill(main ? Color.appBackground.opacity(0.35) : Color.accentPrimary)
                                    .frame(width: g.size.width * p, height: 4)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: main ? 28 : 24, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
    }
}

/// The big Request button, for a title nothing here can play yet, with a line saying what happens.
struct DetailRequestButton: View {
    let label: String
    let hint: String?
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 10) {
                    Image(systemName: DetailIcon.request.systemImage)
                        .scaledFont(.system(size: 20, weight: .semibold))
                    Text(label).scaledFont(.system(size: 16, weight: .bold))
                }
                .foregroundColor(Color(red: 0x04 / 255, green: 0x18 / 255, blue: 0x2F / 255))
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(Color(red: 0x3B / 255, green: 0x9B / 255, blue: 0xFF / 255),
                            in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let hint {
                Text(hint)
                    .scaledFont(.system(size: 13).subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16)
    }
}

/// Where the Request button was, once asked for: what is happening and, while it downloads, how far.
struct DetailStatusCard: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let status: DetailStatus

    var body: some View {
        let t = BadgeTone.status(downloading: status.percent != nil)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(status.title).scaledFont(.system(size: 16, weight: .bold))
                Spacer(minLength: 8)
                if let p = status.percent { Text("\(p)%").scaledFont(.system(size: 15, weight: .bold)) }
            }
            .foregroundStyle(t.ink)
            if let p = status.percent {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.textPrimary.opacity(0.12))
                        Capsule().fill(t.ink).frame(width: g.size.width * CGFloat(p) / 100)
                    }
                }
                .frame(height: 6)
            }
            if let detail = status.detail {
                Text(detail)
                    .scaledFont(.system(size: 13).subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(t.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(t.ink.opacity(0.35), lineWidth: 1))
        .padding(.horizontal, 16)
    }
}

/// The round buttons under the play buttons. Up to four fit; with more, the fourth is More and the
/// rest open in a sheet.
struct DetailActionRow: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let actions: [DetailAction]
    @State private var showMore = false

    var body: some View {
        if !actions.isEmpty {
            let split = DetailLayout.phone(actions)
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(split.round.enumerated()), id: \.offset) { _, a in
                    roundButton(a.label, a.icon.systemImage, accent: a.accent, danger: a.danger, action: a.action)
                        .frame(maxWidth: .infinity)
                }
                if !split.more.isEmpty {
                    roundButton("More", "ellipsis", accent: false, danger: false) { showMore = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 12)
            .sheet(isPresented: $showMore) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(split.more.enumerated()), id: \.offset) { _, a in
                        Button {
                            showMore = false
                            // Whatever it opens has to wait for the sheet to go.
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                a.action()
                            }
                        } label: {
                            HStack(spacing: 16) {
                                Image(systemName: a.icon.systemImage).frame(width: 24)
                                Text(a.label).scaledFont(.system(size: 16))
                                Spacer()
                            }
                            .foregroundColor(a.danger ? .red : .textPrimary)
                            .frame(minHeight: 52)
                            .padding(.horizontal, 24)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 12)
                .presentationDetents([.height(CGFloat(split.more.count) * 52 + 48)])
                .presentationDragIndicator(.visible)
            }
        }
    }

    private func roundButton(_ label: String, _ icon: String, accent: Bool, danger: Bool, action: @escaping () -> Void) -> some View {
        let request = BadgeTone.request
        let ink: Color = danger ? .red : (accent ? request.ink : .textPrimary)
        return Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(accent ? request.fill : Color.textPrimary.opacity(0.08))
                    Image(systemName: icon).scaledFont(.system(size: 19, weight: .semibold))
                }
                .frame(width: 44, height: 44)
                Text(label)
                    .scaledFont(.system(size: 12))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundColor(ink)
            .frame(width: 80)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif

// MARK: - TV

#if os(tvOS)
/// The full-width backdrop hero the playlist's TV pages use: the art behind a leading band and a
/// bottom fade, with the title, the facts line, the badges, the plot and the buttons over it.
struct TVDetailHero<Buttons: View>: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let art: DetailArt?
    let title: String
    let meta: [String]
    let rating: String?
    let plot: String?
    let badges: [String]
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .scaledFont(.displayLarge)
                .foregroundColor(.textPrimary)
                .lineLimit(2)
                .frame(maxWidth: 960, alignment: .leading)
            metaLine
            DetailBadgeRow(badges: badges, large: true)
            if let plot, !plot.isEmpty {
                Text(plot)
                    .scaledFont(.bodySmall.subtext())
                    .foregroundColor(Color.contrastText(.textPrimary.opacity(0.85)))
                    .lineLimit(4)
                    .frame(maxWidth: 760, alignment: .leading)
            }
            // Full width for the buttons, so they wrap rather than run off the edge.
            buttons()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(40)
        .frame(maxWidth: .infinity, minHeight: 620, alignment: .bottomLeading)
        .background {
            ZStack {
                GeometryReader { geo in
                    if let art {
                        art.image(maxPixel: 1920)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                LinearGradient(stops: [
                    .init(color: Color.appBackground, location: 0),
                    .init(color: Color.appBackground, location: 0.12),
                    .init(color: Color.appBackground.opacity(0.92), location: 0.38),
                    .init(color: Color.appBackground.opacity(0.35), location: 0.7),
                    .init(color: Color.appBackground.opacity(0.05), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: Color.appBackground.opacity(0), location: 0.55),
                    .init(color: Color.appBackground, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 40)
    }

    @ViewBuilder private var metaLine: some View {
        if !meta.isEmpty || !(rating?.isEmpty ?? true) {
            HStack(spacing: 10) {
                ForEach(Array(meta.enumerated()), id: \.offset) { idx, part in
                    if idx > 0 { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                    Text(part)
                }
                if let rating, !rating.isEmpty {
                    if !meta.isEmpty { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                    HStack(spacing: 4) {
                        Image(systemName: "star.fill").scaledFont(.system(size: 18))
                        Text(rating)
                    }
                    .foregroundColor(.accentPrimary)
                }
            }
            .scaledFont(.system(size: 22, weight: .medium).subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
        }
    }
}

/// The TV hero's buttons: the play buttons (the first takes focus), or Request when nothing can
/// play; a request's status where its button was; the actions marked for the row; then More, which
/// opens the rest. They wrap onto a second line rather than run off the edge.
struct TVDetailButtons: View {
    let plays: [DetailPlay]
    var request: DetailAction? = nil
    let status: DetailStatus?
    let actions: [DetailAction]
    let menuTitle: String
    var firstFocus: FocusState<Bool>.Binding
    var focusScope: Namespace.ID? = nil
    @State private var moreOpen = false

    var body: some View {
        let split = DetailLayout.tv(actions) { $0.tvRow }
        let requestFirst = plays.isEmpty && request != nil
        CategoryPillsLayout(spacing: 12) {
            ForEach(Array(plays.enumerated()), id: \.offset) { index, play in
                MoviesHeroButton(title: play.detail.map { "\(play.label) · \($0)" } ?? play.label,
                                 systemImage: "play.fill", isPrimary: index == 0, action: play.action)
                    .modifier(FirstFocus(on: index == 0, focus: firstFocus, scope: focusScope))
            }
            if requestFirst, let request {
                MoviesHeroButton(title: request.label, systemImage: DetailIcon.request.systemImage,
                                 isPrimary: true, action: request.action)
                    .modifier(FirstFocus(on: true, focus: firstFocus, scope: focusScope))
            }
            if let status { TVStatusPill(status: status) }
            ForEach(Array(split.row.enumerated()), id: \.offset) { index, a in
                MoviesHeroButton(title: a.label, systemImage: a.icon.systemImage, isPrimary: false, action: a.action)
                    .modifier(FirstFocus(on: index == 0 && plays.isEmpty && !requestFirst, focus: firstFocus, scope: focusScope))
            }
            if !split.more.isEmpty {
                MoviesHeroButton(title: "More", systemImage: "ellipsis", isPrimary: false) { moreOpen = true }
                    .modifier(FirstFocus(on: plays.isEmpty && !requestFirst && split.row.isEmpty,
                                         focus: firstFocus, scope: focusScope))
            }
        }
        .padding(.vertical, 8)
        // The page's width, so Up from a season past the last button still finds the row.
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        // Coming up from the rows below lands on Play or Resume, not the nearest button.
        .defaultFocus(firstFocus, true, priority: .userInitiated)
        .confirmationDialog(menuTitle, isPresented: $moreOpen, titleVisibility: .visible) {
            ForEach(Array(split.more.enumerated()), id: \.offset) { _, a in
                Button(a.label, role: a.danger ? .destructive : nil) {
                    // A dialog it opens would race this one closing.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        a.action()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// Binds the page's first button to its focus driver.
private struct FirstFocus: ViewModifier {
    let on: Bool
    let focus: FocusState<Bool>.Binding
    let scope: Namespace.ID?

    @ViewBuilder func body(content: Content) -> some View {
        if on, let scope {
            content.focused(focus).prefersDefaultFocus(true, in: scope)
        } else if on {
            content.focused(focus)
        } else {
            content
        }
    }
}

/// A request on its way, in the button row. Not focusable: there is nothing to press.
private struct TVStatusPill: View {
    @ObservedObject private var themeLive = ThemeManager.shared
    let status: DetailStatus

    var body: some View {
        let t = BadgeTone.status(downloading: status.percent != nil)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(status.title).scaledFont(.system(size: 18, weight: .bold)).lineLimit(1)
                Spacer(minLength: 6)
                if let p = status.percent { Text("\(p)%").scaledFont(.system(size: 18, weight: .bold)) }
            }
            .foregroundStyle(t.ink)
            if let p = status.percent {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.textPrimary.opacity(0.14))
                        Capsule().fill(t.ink).frame(width: g.size.width * CGFloat(p) / 100)
                    }
                }
                .frame(height: 6)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .frame(width: 380)
        .frame(minHeight: 60)
        .background(t.fill, in: Capsule())
        .overlay(Capsule().stroke(t.ink.opacity(0.4), lineWidth: 1))
    }
}
#endif

// MARK: - Pages without a playlist page around them

/// The top of the media server's page and the request page. The phone gets the poster hero and the
/// plot under the buttons; TV gets the same hero the playlist pages use.
struct DetailHeader: View {
    let art: DetailArt?
    let title: String
    let meta: [String]
    let rating: String?
    let plot: String?
    let badges: [String]
    let plays: [DetailPlay]
    let status: DetailStatus?
    let actions: [DetailAction]
    var request: DetailAction? = nil
    var requestHint: String? = nil
    var firstFocus: FocusState<Bool>.Binding

    var body: some View {
        #if os(tvOS)
        TVDetailHero(art: art, title: title, meta: meta, rating: rating, plot: plot, badges: badges) {
            TVDetailButtons(plays: plays, request: request, status: status, actions: actions,
                            menuTitle: title, firstFocus: firstFocus)
        }
        #else
        VStack(alignment: .leading, spacing: 0) {
            DetailPhoneHeader(backdrop: art, poster: art, title: title, meta: meta, rating: rating,
                              ratingLabel: rating.map { _ in "TMDB" }, badges: badges, plays: plays,
                              status: status, actions: actions, request: request, requestHint: requestHint)
            if let plot, !plot.isEmpty {
                Text(plot)
                    .scaledFont(.system(size: 15).subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
            }
        }
        #endif
    }
}

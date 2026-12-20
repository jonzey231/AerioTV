import SwiftUI

/// The views of the Movies and TV Shows tabs, drawn as on Android: on iPhone and iPad a slim
/// segmented track (one rounded track, the picked view filled in the accent) with the holiday
/// shortcut beside it; on Apple TV text tabs with a short underline under the one showing. The
/// holiday in season is a small outlined chip with an arrow that opens Library with that
/// collection; while it is the filter ([seasonOn]) the chip fills in, shows a cross and clears it.
struct MediaViewSwitcher: View {
    @Binding var selected: MediaSubTab
    var season: SeasonalCollection?
    var seasonOn: Bool = false
    /// Bumped when the holiday is picked from its Browse tile, so on tvOS the remote lands on its
    /// lit chip, the one that clears it.
    var focusSeason: Int = 0
    var onSeason: (SeasonalCollection) -> Void
    @ObservedObject private var themeLive = ThemeManager.shared
    #if os(tvOS)
    @FocusState private var seasonFocused: Bool
    #endif

    var body: some View {
        HStack(spacing: tabSpacing) {
            tabs
            if let season {
                Button { onSeason(season) } label: {
                    EmptyView()
                }
                .buttonStyle(SeasonChipStyle(label: "\(season.emoji) \(season.label)",
                                             mark: SeasonShortcut.mark(on: seasonOn), on: seasonOn))
                .accessibilityLabel(BrowseCopy.seasonShortcut(emoji: season.emoji, label: season.label, on: seasonOn))
                .accessibilityAddTraits(seasonOn ? .isSelected : [])
                .accessibilityHint(seasonOn ? "Clears this collection" : "Opens Library with this collection")
                #if os(tvOS)
                .focused($seasonFocused)
                .onChange(of: focusSeason) { _, _ in
                    // After Library has replaced Browse and the focus engine has settled.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        seasonFocused = true
                    }
                }
                #endif
            }
            #if os(tvOS)
            // The shortcut follows the tabs, as on Android TV.
            Spacer(minLength: 0)
            #endif
        }
        #if os(iOS)
        .padding(.vertical, 4)
        #endif
    }

    @ViewBuilder private var tabs: some View {
        #if os(tvOS)
        ForEach(MediaSubTab.allCases, id: \.self) { tab in
            Button { selected = tab } label: { Text(tab.rawValue) }
                .buttonStyle(ViewTabStyle(selected: selected == tab))
                .accessibilityAddTraits(selected == tab ? .isSelected : [])
        }
        #else
        HStack(spacing: 0) {
            ForEach(MediaSubTab.allCases, id: \.self) { tab in
                let on = selected == tab
                Button { selected = tab } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 14, weight: on ? .semibold : .medium))
                        .lineLimit(1)
                        .foregroundColor(on ? .appBackground : Color.contrastText(.textSecondary))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(on ? Color.accentPrimary : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.elevatedBackground))
        #endif
    }

    #if os(tvOS)
    private var tabSpacing: CGFloat { 8 }
    #else
    private var tabSpacing: CGFloat { 8 }
    #endif
}

#if os(tvOS)
/// One TV tab: the label, lifted and washed when focused, with a short underline when selected.
private struct ViewTabStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 8) {
            configuration.label
                .font(.system(size: 26, weight: selected || isFocused ? .semibold : .medium))
                .lineLimit(1)
                .foregroundColor(isFocused || selected ? .textPrimary : Color.contrastText(.textSecondary))
            Capsule()
                .fill(selected ? Color.accentPrimary : Color.clear)
                .frame(width: 40, height: 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 16).fill(isFocused ? Color.textPrimary.opacity(0.12) : Color.clear))
        .scaleEffect(isFocused ? 1.05 : 1)
        .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}
#endif

/// The holiday shortcut: an outlined chip with an arrow, filled in with a cross while it is the
/// library's filter.
private struct SeasonChipStyle: ButtonStyle {
    let label: String
    let mark: String
    let on: Bool
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    private let size: CGFloat = 22
    #else
    private let isFocused = false
    private let size: CGFloat = 14
    #endif

    func makeBody(configuration: Configuration) -> some View {
        let lit = isFocused || on
        HStack(spacing: size * 0.35) {
            Text(label)
                .lineLimit(1)
                .foregroundColor(lit ? .textPrimary : Color.contrastText(.textSecondary))
            Text(mark)
                .foregroundColor(.accentPrimary)
        }
        .font(.system(size: size))
        .padding(.horizontal, size * 0.85)
        .padding(.vertical, size * 0.43)
        .background(Capsule().fill(isFocused ? Color.textPrimary.opacity(0.12)
                                   : (on ? Color.accentPrimary.opacity(0.18) : Color.clear)))
        .overlay(Capsule().strokeBorder(lit ? Color.accentPrimary : Color.contrastText(.textSecondary).opacity(0.45),
                                        lineWidth: isFocused ? 3 : 1))
        .scaleEffect(isFocused ? 1.05 : 1)
        .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Tells the views row which collection filters the Movies library, so the holiday shortcut can
/// show itself on and clear it. Only the Library page's Movies list reports.
struct ReportsLibraryCollection: ViewModifier {
    let active: SeasonalCollection?
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: active) { _, c in if enabled { MediaBrowsePick.shared.activeCollection = c } }
            .onAppear { if enabled { MediaBrowsePick.shared.activeCollection = active } }
            .onDisappear { if enabled { MediaBrowsePick.shared.activeCollection = nil } }
    }
}

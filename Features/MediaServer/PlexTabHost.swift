import SwiftData
import SwiftUI

/// Wraps the Movies or TV Shows tab. With Plex or a request server connected it has two views,
/// For You, Library and Browse. With neither it is the playlist content and nothing else, so
/// the tab is exactly what it was.
struct PlexTabHost<Playlist: View>: View {
    let kind: PlexKind
    /// Whether the active playlist has anything for this tab.
    let playlistHasContent: Bool
    /// The switchers hide while a title page covers the tab.
    var detailPushed: Bool = false
    /// Whether this tab is the one on screen. Leaving it from the tab bar resets the view, so the
    /// next visit lands on For You; moving around inside the tab keeps it.
    var isSelected: Bool = true
    @ViewBuilder var playlist: () -> Playlist
    @ObservedObject private var m = MediaServerManager.shared
    @ObservedObject private var pick = MediaBrowsePick.shared
    @State private var view = MediaSubTab.forYou
    @State private var query = ""
    /// Counts holiday picks from Browse, so the views row can put the remote on its chip.
    @State private var seasonFocus = 0

    @State private var signingIn = false

    var body: some View {
        tab
            .safeAreaInset(edge: .top, spacing: 0) {
                if !detailPushed && m.asksForPlex { plexPrompt }
            }
            .sheet(isPresented: $signingIn) {
                NavigationStack {
                    MediaServerSettingsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Done") { signingIn = false } }
                        }
                }
            }
            .onChange(of: isSelected) { _, selected in
                if !selected { view = .forYou }
            }
    }

    @ViewBuilder private var tab: some View {
        if m.anyConnected {
            content.modifier(KeepMatchesCurrent())
        } else {
            content
        }
    }

    private var plexPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SharedSetup.plexPrompt).font(.callout)
            HStack(spacing: 12) {
                Button("Sign In") { signingIn = true }.buttonStyle(.borderedProminent)
                Button("Not Now") { m.dismissPlexPrompt() }.buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, msEdge)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var content: some View {
        if !m.anyConnected {
            playlist()
        } else {
            VStack(spacing: 0) {
                if !detailPushed {
                    MediaViewSwitcher(selected: $view, season: seasonal, seasonOn: seasonOn, focusSeason: seasonFocus,
                                      onSeason: toggleSeason)
                        .padding(.horizontal, msEdge)
                        .padding(.vertical, 6)
                }
                if view == .library && !detailPushed { noAnswer }
                if view == .browse {
                    MediaBrowseView(kind: kind, showCollections: playlistHasContent,
                                    onCollection: pickFromBrowse,
                                    onBrand: brandHandler,
                                    playlist: playlistHasContent ? PlaylistLookup(store: VODStore.shared, open: openOnLibrary) : nil)
                } else if view == .library {
                    library
                } else if playlistHasContent {
                    // The playlist's page carries For You: its Continue Watching, Watchlist,
                    // Recommended and Collections, with the server rows under them.
                    playlist().environment(\.mediaSubTab, .forYou)
                } else {
                    MediaForYouView(kind: kind)
                }
            }
        }
    }

    /// Servers whose titles are missing from the library because they did not answer.
    @ViewBuilder private var noAnswer: some View {
        if let text = MediaServerCopy.noAnswer(m.silentServers, "titles") {
            HStack(spacing: 12) {
                Text(text).font(.callout).foregroundStyle(.secondary)
                Button("Retry") { Task { await m.retrySilentServers() } }.buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, msEdge)
            .padding(.vertical, 6)
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    /// The collection in season this month, for the pill beside the views; Movies only, and only
    /// with a playlist library for it to filter.
    private var seasonal: SeasonalCollection? {
        guard kind == .movies, playlistHasContent else { return nil }
        let month = Calendar.current.component(.month, from: Date())
        return SeasonalCollection.ordered(month: month).first { $0.months.contains(month) }
    }

    /// Whether the holiday shortcut is on: its collection filters the library on screen.
    private var seasonOn: Bool {
        SeasonShortcut.isOn(season: seasonal, active: view == .library ? pick.activeCollection : nil)
    }

    /// The shortcut opens its holiday, or clears it when it is already the filter.
    private func toggleSeason(_ c: SeasonalCollection) {
        if seasonOn { MediaBrowsePick.shared.clearCollection = true } else { pickCollection(c) }
    }

    /// A collection filters the playlist's library, so it opens there.
    private func pickCollection(_ c: SeasonalCollection) {
        MediaBrowsePick.shared.collection = c
        view = .library
    }

    /// The holiday in season picked from its tile: its chip in the views row is lit and clears
    /// it, so the remote goes there rather than to a second chip over the grid.
    private func pickFromBrowse(_ c: SeasonalCollection) {
        pickCollection(c)
        if c == seasonal { seasonFocus += 1 }
    }

    /// A studio or network filters the playlist's library, so it opens there.
    /// A studio or network filters the playlist's library when there is one; otherwise Browse
    /// shows its titles itself.
    private var brandHandler: ((Brand) -> Void)? {
        guard playlistHasContent else { return nil }
        return { b in pickBrand(b) }
    }

    private func pickBrand(_ b: Brand) {
        MediaBrowsePick.shared.brand = b
        view = .library
    }

    /// A playlist title picked from a studio or network opens on the library's page.
    private func openOnLibrary(_ item: VODDisplayItem) {
        MediaBrowsePick.shared.openItem = item
        view = .library
    }

    /// One library (Android dd45333e): with a playlist, Plex's own titles are tiles in its grid
    /// and search, so nobody has to know where something lives before looking for it.
    @ViewBuilder private var library: some View {
        if playlistHasContent {
            playlist().environment(\.mediaSubTab, .library)
        } else if m.serverConnected {
            PlexBrowseView(kind: kind)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TextField(kind == .movies ? "Search Movies" : "Search TV Shows", text: $query)
                        .padding(.horizontal, msEdge)
                    RequestSearchRow(kind: kind, query: query)
                }
                .padding(.vertical, 12)
            }
        }
    }
}

/// Asks for news when the tab opens, when the app comes back to it, and each minute while it is up.
private struct KeepMatchesCurrent: ViewModifier {
    @Query private var servers: [ServerConnection]
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                // Its own task: leaving the tab must not cut a read in half. Skipped while
                // something plays: the tab stays mounted under the player, and a library refresh
                // or a catalog check must never compete with playback.
                let known = servers
                if MediaServerManager.shared.mayWorkInBackground { Task {
                    await MediaServerManager.shared.reloadLibraryIfStale()
                    await VODStore.shared.checkForNewTitles(servers: known)
                    // Keeps the percent on the posters moving while something is coming down.
                    let media = MediaServerManager.shared
                    if media.openRequests.contains(where: { $0.state == .downloading }) { await media.refreshRequests() }
                } }
                for _ in 0..<3 {
                    try? await Task.sleep(for: .seconds(20))
                    if Task.isCancelled { return }
                    // A server that did not answer is asked again before the minute is up.
                    if !MediaServerManager.shared.silentServers.isEmpty { Task { await MediaServerManager.shared.askSilentServers() } }
                }
            }
        }
    }
}

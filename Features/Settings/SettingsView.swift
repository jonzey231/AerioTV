import SwiftUI
import SwiftData

struct SettingsView: View {
    /// The ONE hint under the playlist list, on iPhone, iPad and Apple
    /// TV, and the same string Android uses (Settings redesign Phase 3
    /// item 5). It replaces the two gesture hints that used to teach
    /// tap-the-circle and long-press.
    /// Phase 3 (Logan 2026-09-18): iOS/iPadOS rows carry a tappable
    /// radio, so the hint names it. tvOS keeps its own wording because
    /// the TV row is a single focus stop with no tappable circle.
    #if os(tvOS)
    static let playlistFooterHint = "Select a playlist to open it, then Set Active in its Actions to make it active."
    #else
    static let playlistFooterHint = "Tap a playlist to open it, or its circle to make it active."
    #endif

    #if os(tvOS)
    @Binding var selectedTab: AppTab
    /// Mirrors "is a Settings subview currently pushed" up to
    /// MainTabView so its outer `.onExitCommand` handler knows when
    /// to request a pop (`popRequested`) vs. when to fall through to
    /// its default behaviour (switch to Live TV).
    @Binding var isSubviewPushed: Bool
    /// MainTabView flips this to `true` on a Menu press while a
    /// Settings subview is pushed. We watch it via `.onChange` and
    /// pop the innermost level, then reset the binding.
    @Binding var popRequested: Bool
    #endif
    /// Observes ThemeManager so SettingsView's body re-evaluates on
    /// every `selectedTheme` / `useCustomAccent` / `customAccentHex`
    /// change. Without this, child rows that pass `iconColor: .accentPrimary`
    /// (a computed property that reads `ThemeManager.shared.accent`)
    /// keep the old Color value because SettingsView never invalidates
    /// the rows are reconstructed only when SettingsView itself
    /// re-renders. v1.6.8 user report: switching themes left
    /// stale-coloured icons on App Settings + iCloud rows. Adding
    /// the observer fixes the cascade by forcing re-render on every
    /// theme mutation.
    @ObservedObject private var theme = ThemeManager.shared
    /// Follow-up 12: a Child sees exactly Android's Child Settings (RoleRules
    /// CHILD_SETTINGS_SECTIONS plus Manage Profiles); nothing about playlists.
    @ObservedObject private var profileManager = ProfileManager.shared
    private var isChild: Bool { profileManager.activeRoleNow == .child }
    private func shows(_ d: SettingsDestination) -> Bool {
        RoleRules.settingsSectionVisible(profileManager.activeRoleNow, d.rawValue)
    }
    /// The active Dispatcharr playlist, whose profiles Manage Profiles shows.
    private var childPlaylistId: String? { DsyncLocal.activeDispatcharrPlaylist()?.id.uuidString }
    /// Where a Child lands on the two-pane layouts (Android: Live TV).
    private static let childRoot = SettingsRoute.category(.liveTV)
    /// Whether [route] may show for the active role; a Child's hidden pages land on its root.
    private func allowed(_ route: SettingsRoute) -> Bool {
        guard isChild else { return route != .category(.manageProfiles) }
        switch route {
        case .category(let d): return d == .manageProfiles || shows(d)
        case .server, .editServer: return false
        }
    }
    // Stored order, kept for the model and for iCloud sync. Every
    // playlist list in Settings presents `sortedServers` (alphabetical)
    // instead; nothing writes `sortOrder` from this screen any more.
    @Query(sort: [
        SortDescriptor(\ServerConnection.sortOrder, order: .forward),
        SortDescriptor(\ServerConnection.createdAt, order: .forward)
    ])
    private var servers: [ServerConnection]

    /// Presentation-only alphabetical order for every playlist list in
    /// Settings (Logan 2026-09-18). `localizedStandardCompare` is
    /// case-insensitive and numeric-aware, so "Playlist 2" sorts before
    /// "Playlist 10". Ties fall back to `createdAt` then `id` so the
    /// order is stable. Nothing here touches `sortOrder` or the sync
    /// payload; the stored order is untouched.
    private var sortedServers: [ServerConnection] {
        servers.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) {
            case .orderedAscending:  return true
            case .orderedDescending: return false
            case .orderedSame:
                if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
                return a.id.uuidString < b.id.uuidString
            }
        }
    }
    @Environment(\.modelContext) private var modelContext
    @State private var showAddServer = false
    #if os(iOS)
    /// Set up a TV (docs/DeviceSetupHandoff.md) for the active playlist.
    @State private var showSetUpTv = false
    @ObservedObject private var setupCenter = SetupTvOfferCenter.shared
    #endif
    @State private var serverToDelete: ServerConnection? = nil
    @State private var serverToEdit: ServerConnection? = nil
    @State private var showDeleteAlert = false
    /// Settings search (SettingsSearchIndex). iPhone and iPad: the inline
    /// field at the top of the root and the iPad sidebar. Apple TV: the
    /// Search Settings pane, which keeps its query while another pane shows.
    @State private var settingsQuery = ""
    /// Recordings saved on this device from the playlist being deleted (the prompt's variant).
    @State private var deleteDeviceCount = 0

    private func deleteServer(keepRecordings: Bool) {
        guard let server = serverToDelete else { return }
        performServerCascadeDelete(server, servers: Array(servers), modelContext: modelContext,
                                   keepDeviceRecordings: keepRecordings)
    }
    /// Read-only here: the Sync row's value on the Settings root. The
    /// toggle itself lives on SyncSettingsView.
    @AppStorage("iCloudSyncEnabled") private var iCloudSyncEnabled = iCloudSyncEnabledDefault
    @AppStorage(DispatcharrSyncManager.enabledKey) private var dispatcharrSyncEnabled = false
    #if os(tvOS)
    @State private var navPath = NavigationPath()
    @ObservedObject private var tvNavState = TVSettingsNavState.shared
    /// Tracks classic-`NavigationLink` pushes that bypass `navPath`
    /// (ServerDetailView, MyRecordingsView). Combined with `navPath`
    /// to compute `isSubviewPushed`.
    @StateObject private var dismissStack = SettingsDismissStack()
    #endif

    #if os(iOS)
    // Phase 4 (plan A2): iPad split-view state. Optional so a cleared
    // selection falls back to Playlists.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var padSelection: SettingsRoute? = .category(.playlists)
    /// Bumped by the `playlists` deep link on the single-column layout:
    /// Playlists is the first section of the root list there, so the
    /// link pops to the root and scrolls to its top.
    @State private var phoneScrollToPlaylistsToken = 0
    /// Phase 2 (2026-09-17): whether the Settings tab is currently wide
    /// enough for two panes. Written by the GeometryReader at the tab
    /// root; read by the deep-link handler so `aerio://settings/<page>`
    /// picks the right target (sidebar selection vs. phone push) in every
    /// width case, including Split View and Stage Manager.
    @State private var padSplitActive = false
    /// Tint strength for the selected sidebar row. Faint on purpose: the
    /// row reads as selected without becoming a solid block.
    private static let padSidebarSelectionOpacity: Double = 0.16
    /// iPhone push stack. Only the `aerio://settings/<page>` deep link
    /// writes to it; the visible rows stay classic
    /// `NavigationLink(destination:)` pushes.
    @State private var phonePath = NavigationPath()
    #endif

    var body: some View {
        // Menu-button routing on tvOS:
        //
        // MainTabView's `.onExitCommand { handleMenuPress() }` on the
        // outer TabView intercepts every Menu press before the inner
        // NavigationStack, or any per-destination `.onExitCommand`,
        // can react. (Same constraint that drives the VOD
        // `isVODDetailPushed` pattern.) So we don't attach a handler
        // here; we let MainTabView detect the pushed state and drive
        // pops explicitly.
        //
        // Coordination:
        //   • `isSubviewPushed` (binding up to MainTabView) mirrors
        //     `navPath.count > 0 || dismissStack.depth > 0`.
        //   • MainTabView's `handleMenuPress()` sees `isSubviewPushed`
        //     and flips `popRequested` instead of switching tabs.
        //   • The `.onChange(of: popRequested)` in
        //     `settingsNavigationStack` pops the innermost level,
        //     classic dismiss stack first, then navPath, and resets
        //     the flag. Repeated Menu presses peel levels off one at
        //     a time until we're back at the Settings root, at which
        //     point MainTabView's fallthrough switches to Live TV.
        //
        // See also `SettingsDismissStack` and
        // `trackedAsClassicSettingsChild()` at the bottom of this file
        // for how classic-`NavigationLink(destination:)` pushes
        // (ServerDetailView, DVR → MyRecordingsView) opt into the
        // same pop mechanism despite bypassing `navPath`.
        settingsNavigationStack
            #if os(iOS)
            // One Edit Playlist mechanism on iPhone and iPad: pushed pages
            // (ServerDetailView) set the root's `serverToEdit`, the same
            // binding the row context menu and the deep link use.
            .environment(\.editPlaylist, EditPlaylistAction { serverToEdit = $0 })
            #endif
            // aerio://settings/<page>. Warm app: the notification. Cold
            // launch: the page parked on SettingsDeepLink before this view
            // existed, consumed on the first mount.
            .onAppear {
                if let page = SettingsDeepLink.shared.consumePending() {
                    applySettingsDeepLink(page)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .aerioOpenSettingsPage)) { note in
                guard let raw = note.userInfo?["page"] as? String,
                      let page = SettingsDeepLinkPage(rawValue: raw) else { return }
                _ = SettingsDeepLink.shared.consumePending()
                applySettingsDeepLink(page)
            }
            // The role became Child (or left it): close every page the new role cannot see.
            .onChange(of: isChild) { _, _ in closeHiddenPages() }
            .onAppear { closeHiddenPages() }
    }

    /// Follow-up 12: no page, sheet, or selection a Child may not see stays open.
    private func closeHiddenPages() {
        guard isChild else {
            #if os(tvOS)
            if tvSelection == .category(.manageProfiles) { tvSelection = .category(.playlists) }
            #else
            if padSelection == .category(.manageProfiles) { padSelection = .category(.playlists) }
            #endif
            return
        }
        serverToEdit = nil
        serverToDelete = nil
        showDeleteAlert = false
        showAddServer = false
        #if os(tvOS)
        navPath = NavigationPath()
        if !allowed(tvSelection) { tvSelection = Self.childRoot }
        #else
        showSetUpTv = false
        phonePath = NavigationPath()
        if let sel = padSelection, !allowed(sel) { padSelection = Self.childRoot }
        #endif
    }

    // MARK: - Settings deep link

    /// Drives the existing navigation for a `aerio://settings/<page>` URL.
    /// Unknown pages arrive here already folded into `.root`.
    @MainActor
    private func applySettingsDeepLink(_ requested: SettingsDeepLinkPage) {
        var page = requested
        // A Child opens only its own pages; anything else lands on the Settings root.
        if !RoleRules.deepLinkAllowed(profileManager.activeRoleNow, page.rawValue) {
            debugLog("🔗 SettingsView: deep link page=\(page.rawValue) is not for a Child; Settings root")
            page = .root
        }
        // Manage Profiles outside Child mode is the playlist page (its Profiles section).
        if page == .manageProfiles && !isChild { page = .playlistDetail }
        let activeServer = servers.first(where: { $0.isActive }) ?? servers.first
        // Edit Playlist may name a playlist other than the active one.
        let editTarget = SettingsDeepLink.shared.takeEditPlaylistID()
            .flatMap { id in servers.first(where: { $0.id == id }) } ?? activeServer
        debugLog("🔗 SettingsView: deep link page=\(page.rawValue)")
        // A short hop off the current turn so the navigation container has
        // finished mounting (cold launch lands here inside the first
        // onAppear, before the stack/rail can accept a programmatic move).
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            #if os(tvOS)
            switch page {
            case .root:
                navPath = NavigationPath()
                tvSelection = isChild ? Self.childRoot : .category(.playlists)
                railReturnToken += 1
            case .manageProfiles:
                navPath = NavigationPath()
                tvSelection = .category(.manageProfiles)
                tvDetailFocusToken += 1
            case .playlistDetail:
                navPath = NavigationPath()
                if let server = activeServer { tvSelection = .server(server.id) }
                tvDetailFocusToken += 1
            case .editPlaylist:
                if let server = editTarget {
                    tvSelection = .server(server.id)
                    navPath = NavigationPath()
                    navPath.append(SettingsRoute.editServer(server.id))
                }
            default:
                navPath = NavigationPath()
                if let dest = page.category {
                    tvSelection = .category(dest)
                    tvDetailFocusToken += 1
                }
            }
            #else
            // Phase 2: the split is width-driven, so the deep link
            // follows the CURRENT layout rather than the size class.
            let isPad = padSplitActive
            switch page {
            case .root:
                phonePath = NavigationPath()
                padSelection = isChild ? Self.childRoot : .category(.playlists)
            case .manageProfiles:
                if isPad {
                    padSelection = .category(.manageProfiles)
                } else {
                    phonePath = NavigationPath()
                    phonePath.append(SettingsRoute.category(.manageProfiles))
                }
            case .playlistDetail:
                guard let server = activeServer else { return }
                if isPad {
                    padSelection = .server(server.id)
                } else {
                    phonePath = NavigationPath()
                    phonePath.append(SettingsRoute.server(server.id))
                }
            case .editPlaylist:
                guard let server = editTarget else { return }
                // Edit is a sheet on both iPhone and iPad.
                if isPad { padSelection = .server(server.id) } else { phonePath = NavigationPath() }
                serverToEdit = server
            case .playlists:
                // iPad split: the Playlists pane. Single column (iPhone,
                // narrow iPad): there is no Playlists page, the playlists
                // are the root's first section, so pop to the root and
                // scroll there. Pushing .category(.playlists) here used to
                // land on an EmptyView destination (black screen).
                if isPad {
                    padSelection = .category(.playlists)
                } else {
                    phonePath = NavigationPath()
                    phoneScrollToPlaylistsToken += 1
                }
            case .remote:
                // Remote Control is tvOS-only: fall back to the root.
                phonePath = NavigationPath()
                padSelection = .category(.playlists)
            default:
                guard let dest = page.category else { return }
                if isPad {
                    padSelection = .category(dest)
                } else {
                    phonePath = NavigationPath()
                    phonePath.append(SettingsRoute.category(dest))
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private var settingsNavigationStack: some View {
        #if os(tvOS)
        NavigationStack(path: $navPath) { settingsContent }
            .id(isChild)
            // Expose the dismiss stack to any classic-pushed destination
            // that opts in via `.trackedAsClassicSettingsChild()`.
            .environmentObject(dismissStack)
            // Mirror "is any subview pushed" up to MainTabView. Both
            // sources update independently: navPath via SwiftUI state
            // change, dismissStack.depth via its own @Published.
            .onChange(of: navPath.count) { old, new in
                SettingsFocusLog.log("navPath \(old) -> \(new)")
                syncIsSubviewPushed()
            }
            .onChange(of: tvFocusInDetail) { _, _ in
                syncIsSubviewPushed()
            }
            .onReceive(dismissStack.$depth) { _ in
                syncIsSubviewPushed()
            }
            // MainTabView's Menu handler flips `popRequested` true
            // when a Settings subview is pushed. Pop the innermost
            // level, classic stack first (LIFO), then navPath.
            .onChange(of: popRequested) { _, requested in
                guard requested else { return }
                SettingsFocusLog.log("menu handled by SettingsView.performOnePop (classic depth \(dismissStack.depth), navPath \(navPath.count), focusInDetail \(tvFocusInDetail))")
                performOnePop()
                popRequested = false
            }
            // One key for everything MainTabView's tab latch needs to know
            // about this tab (Logan 2026-11-05, "just add the tabs when done
            // adding the playlist"): a tab inserted while Settings is up
            // rebuilds this view, so the latch only inserts on the root or
            // the Playlists page with no flow presented, and this view puts
            // the rail and focus back on its next mount.
            .onChange(of: tvNavStateKey, initial: true) { _, _ in
                publishTVNavState()
                applyPendingTVRestore("insert under a live Settings view", onMount: false)
            }
            .onAppear { applyPendingTVRestore("Settings view mounted", onMount: true) }
        #else
        // Phase 4 (plan A2): explicit idiom fork rather than trusting
        // NavigationSplitView's collapse heuristics, so the iPhone view
        // tree stays byte-identical.
        //
        // Phase 2 (2026-09-17): the fork is now decided by the Settings
        // tab's AVAILABLE WIDTH, not by the horizontal size class alone.
        // iPad Split View at 50% and Stage Manager windows report a
        // compact size class but are still 600 pt or wider, so they now
        // get two panes; a narrow Slide Over stays a single list. The
        // iPhone is excluded by idiom, so its tree is untouched.
        //
        // Measured with a GeometryReader and nothing else: no preference
        // keys, and nothing derived from the geometry feeds a sibling's
        // padding (that shape loops the layout, per the iPhone Guide
        // regression of 2026-09).
        if UIDevice.current.userInterfaceIdiom == .pad {
            GeometryReader { geo in
                let width = geo.size.width
                let height = geo.size.height
                let split = SettingsMetrics.padWantsSplit(width: width, height: height)
                Group {
                    if split {
                        padSplitRoot(availableWidth: width)
                    } else {
                        NavigationStack(path: $phonePath) { settingsContent }.id(isChild)
                    }
                }
                .frame(width: width, height: height)
                .onAppear { padSplitActive = split }
                .onChange(of: split) { _, nowSplit in
                    handleSplitChange(toSplit: nowSplit)
                }
            }
        } else {
            NavigationStack(path: $phonePath) { settingsContent }.id(isChild)
        }
        #endif
    }

    #if os(tvOS)
    private var tvNavStateKey: String {
        "\(tvSelection)|\(showAddServer)|\(navPath.count)|\(dismissStack.depth)|\(tvFocusInDetail)|\(tvNavState.restoreToken)"
    }

    /// Puts the rail and focus back after MainTabView inserted a tab while
    /// this tab was selected (measured on the tvOS simulator 2026-11-05: the
    /// insert dropped focus from the Playlists page row to the rail's
    /// Playlists row about 100 ms later, with or without a rebuild). The
    /// focus assert waits past that re-entry so it is the last word.
    private func applyPendingTVRestore(_ reason: String, onMount: Bool) {
        guard let restore = TVSettingsNavState.shared.takeRestore(onMount: onMount) else { return }
        SettingsFocusLog.log("restore (\(reason)): \(restore.selection) panes=\(restore.focusInPanes) detail=\(restore.focusInDetail)")
        let target = allowed(restore.selection) ? restore.selection : Self.childRoot
        tvSelection = target
        guard restore.focusInPanes else { return }
        // Until the assert below, a rail row the focus engine picks on its
        // own does not become the selection: after a real parked-bar heal
        // the engine put focus on the Playlists row 20 ms after the mount,
        // the selection followed, and the assert then landed on Playlists
        // (simulator log 2026-11-13 11:35:44, a pop from a scrolled Sync
        // Categories page).
        TVSettingsNavState.shared.holdsSelection = true
        TVSettingsNavState.shared.holdReturnsToRail = !restore.focusInDetail
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            TVSettingsNavState.shared.holdsSelection = false
            tvSelection = target
            if restore.focusInDetail { tvDetailFocusToken += 1 } else { railReturnToken += 1 }
        }
    }

    private func publishTVNavState() {
        TVSettingsNavState.shared.update(
            selection: tvSelection,
            isPushed: !navPath.isEmpty || dismissStack.depth > 0,
            isPresentingFlow: showAddServer,
            focusInDetail: tvFocusInDetail)
    }

    /// Computes `isSubviewPushed` from both navPath and the classic
    /// dismiss stack and writes it through the binding only when the
    /// value actually changes (avoids invalidating MainTabView on
    /// every navPath mutation of the same emptiness).
    private func syncIsSubviewPushed() {
        // Phase 3: focus sitting in the detail pane counts as "pushed" so
        // MainTabView routes Menu here; performOnePop then returns focus to
        // the rail instead of popping navigation. The Menu-swallow contract
        // with MainTabView is preserved, not replaced (plan A3).
        let pushed = !navPath.isEmpty || dismissStack.depth > 0 || tvFocusInDetail
        if isSubviewPushed != pushed {
            isSubviewPushed = pushed
        }
    }

    /// Pops one level. Classic stack takes priority so nested
    /// scenarios (DVR navPath → MyRecordings classic) peel off the
    /// innermost view first, matching user expectation.
    private func performOnePop() {
        if dismissStack.depth > 0 {
            SettingsFocusLog.log("menu pop: classic dismiss stack top")
            dismissStack.popTop()
        } else if !navPath.isEmpty {
            SettingsFocusLog.log("menu pop: navPath removeLast")
            navPath.removeLast()
        } else if tvFocusInDetail {
            SettingsFocusLog.log("menu pop: detail pane to rail (railReturnToken)")
            // Nothing pushed: Menu in the detail pane returns focus to the
            // rail. Menu in the rail keeps falling through to MainTabView's
            // default (exit toward the tab bar).
            railReturnToken += 1
        }
    }
    #endif

    /// Space added above the first section's header so the gap under the
    /// large title reads like the gap between sections (owner 2026-11-13,
    /// measured on iPhone 17: title to PLAYLISTS about 26 pt of air against
    /// about 32 pt from a card to the next header).
    static let firstHeaderTopPad: CGFloat = 6

    @ViewBuilder
    private var settingsContent: some View {
            ZStack {
                Color.appBackground.ignoresSafeArea()

                #if os(tvOS)
                tvSplitRoot
                #else
                ScrollViewReader { rootProxy in
                List {
                    // The re-tap-the-tab anchor is the first section's header
                    // ("settings.top"). It used to be a zero-height row of its
                    // own, which still made an empty section: the gap under the
                    // large title was about twice the gap between sections
                    // (owner 2026-11-13).
                    // MARK: - Search
                    // Inline field above everything else; while it has text,
                    // the results replace the root's sections. A Child's
                    // Settings has no search (four pages, no need).
                    if !isChild {
                        Section {
                            SettingsSearchField(text: $settingsQuery)
                                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                        .listSectionSeparator(.hidden)
                    }
                    if isSearchingSettings {
                        phoneSearchResults
                    } else {
                    // MARK: - Set up a TV banner
                    // The TV the dock card offers (one shared discovery and
                    // gating), at the top of the Settings root.
                    if let t = setupCenter.offer {
                        SetupTvSettingsBanner(target: t,
                                              onSetUp: { setupCenter.setUp(t) },
                                              onDismiss: { setupCenter.dismiss(t) })
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    // MARK: - Playlists Section (never for a Child)
                    if !isChild {
                    Section {
                        if servers.isEmpty {
                            HStack {
                                Spacer()
                                VStack(spacing: 8) {
                                    Image(systemName: "list.and.film")
                                        .scaledFont(.system(size: 28))
                                        .foregroundColor(Color.contrastText(.textTertiary))
                                    Text("No playlists added")
                                        .scaledFont(.bodyMedium.subtext())
                                        .foregroundColor(Color.contrastText(.textTertiary))
                                }
                                Spacer()
                            }
                            .padding(.vertical, 20)
                            .listRowBackground(Color.cardBackground)
                        } else {
                            ForEach(sortedServers) { server in
                                NavigationLink(destination: ServerDetailView(server: server)) {
                                    ServerListRow(server: server,
                                                  onActivate: { setActiveServer(server) })
                                }
                                #if os(iOS)
                                .buttonStyle(PressableButtonStyle())
                                #endif
                                .listRowBackground(Color.cardBackground)
                                .contextMenu {
                                    Button { serverToEdit = server } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        serverToDelete = server
                                        deleteDeviceCount = PlaylistLockdown.deviceRecordings(server, in: modelContext).count
                                        showDeleteAlert = true
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            // Drag-to-reorder removed 2026-09-18: the list
                            // is presented alphabetically, so a manual
                            // order has nowhere to show. `sortOrder` is
                            // left untouched in the model and in sync.
                        }

                        Button {
                            showAddServer = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "plus.circle.fill")
                                    .scaledFont(.system(size: 20))
                                    .foregroundStyle(LinearGradient.accentGradient)
                                Text("Add Playlist")
                                    .scaledFont(.bodyMedium)
                                    .foregroundColor(Color.contrastText(.accentPrimary))
                            }
                            // The whole row, not just the icon and text (owner 2026-11-13).
                            .settingsRowHitTarget()
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        .listRowBackground(Color.cardBackground)

                    } header: {
                        Text("Playlists")
                            .sectionHeaderStyle()
                            .padding(.top, Self.firstHeaderTopPad)
                            .id("settings.top")
                    } footer: {
                        if !servers.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                // Phase 3 item 5: one sentence, identical
                                // to the Android string. The old pair
                                // ("Tap ○ to set the active playlist" /
                                // "Long press to edit or delete") taught
                                // two hidden gestures for something the
                                // detail page now does in the open.
                                // The dim footer style on every platform (Apple TV
                                // drew it in the brighter secondary color).
                                Label(Self.playlistFooterHint, systemImage: "list.bullet")
                                    .settingsFooterStyle()
                            }
                            .padding(.top, 4)
                        }
                    }
                    #if os(iOS)
                    .listSectionSeparator(.hidden)
                    #endif
                    // MARK: - Set up another device
                    // Its own card under the Playlists card and its hint, no
                    // header (owner 2026-11-13); the Playlists card holds only
                    // the playlists and Add Playlist. Same gate as before.
                    if SetupGate.canSetUpTv(servers.first(where: \.isActive)) {
                        Section {
                            SetUpTvSettingsRow(subtitle: SetUpTvSettingsRow.listSubtitle) { showSetUpTv = true }
                                .listRowBackground(Color.cardBackground)
                        }
                    }
                    }

                    // MARK: - App
                    Section {
                        NavigationLink(destination: LiveTVSettingsView()) {
                            SettingsRow(icon: "tv.fill", iconColor: .accentPrimary,
                                        title: "Live TV", subtitle: "Guide, groups, badges, colors")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        NavigationLink(destination: PlayerSettingsView()) {
                            SettingsRow(icon: "play.rectangle.fill", iconColor: .accentPrimary,
                                        title: "Player", subtitle: "Info card, rewind, gestures, multiview")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        if shows(.moviesTV) {
                        NavigationLink(destination: MoviesTVSettingsView()) {
                            SettingsRow(icon: "film.fill", iconColor: .accentPrimary,
                                        title: "Movies & TV Shows", subtitle: "Library refresh, posters")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                        if shows(.dvr) {
                        NavigationLink(destination: DVRSettingsView()) {
                            SettingsRow(icon: "record.circle", iconColor: .red,
                                        title: "DVR", subtitle: "Recordings, buffers, storage")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                    } header: {
                        // A Child has no Playlists section: App comes first.
                        if isChild {
                            Text("App")
                                .sectionHeaderStyle()
                                .padding(.top, Self.firstHeaderTopPad)
                                .id("settings.top")
                        } else {
                            Text("App")
                                .sectionHeaderStyle()
                        }
                    }
                    .listRowBackground(Color.cardBackground)
                    #if os(iOS)
                    .listSectionSeparator(.hidden)
                    #endif

                    // MARK: - Device
                    Section {
                        NavigationLink(destination: AppearanceSettingsView()) {
                            SettingsRow(icon: "paintbrush.fill", iconColor: .accentPrimary,
                                        title: "Appearance", subtitle: "Theme, text size, time format")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        if shows(.general) {
                        NavigationLink(destination: GeneralSettingsView()) {
                            SettingsRow(icon: "switch.2", iconColor: .accentPrimary,
                                        title: "General", subtitle: "Startup, refresh, network")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                        if shows(.recommended) {
                        NavigationLink(destination: RecommendedSettingsView()) {
                            SettingsRow(icon: "wand.and.stars", iconColor: .accentPrimary,
                                        title: "Recommended Settings",
                                        subtitle: RecommendedSettingsView.rowSubtitle)
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                        if shows(.sync) {
                        NavigationLink(destination: SyncSettingsView()) {
                            SettingsRow(icon: "icloud.fill", iconColor: .accentPrimary,
                                        title: "Sync", subtitle: syncValueLabel)
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                    } header: {
                        Text("Device")
                            .sectionHeaderStyle()
                    }
                    .listRowBackground(Color.cardBackground)
                    #if os(iOS)
                    .listSectionSeparator(.hidden)
                    #endif

                    // MARK: - Developer & About
                    Section {
                        if shows(.developer) {
                        NavigationLink(destination: DeveloperSettingsView()) {
                            SettingsRow(icon: "ladybug.fill", iconColor: .accentSecondary,
                                        title: "Developer",
                                        subtitle: "Debug logging & diagnostics")
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                        }
                        NavigationLink(destination: AboutSettingsView()) {
                            SettingsRow(icon: "info.circle.fill", iconColor: .accentPrimary,
                                        title: "About", subtitle: AboutInfo.version)
                        }
                        #if os(iOS)
                        .buttonStyle(PressableButtonStyle())
                        #endif
                    }
                    .listRowBackground(Color.cardBackground)
                    #if os(iOS)
                    .listSectionSeparator(.hidden)
                    #endif

                    // MARK: - Manage Profiles (a Child's only way out, Admin PIN)
                    if isChild, let pid = childPlaylistId {
                        Section {
                            NavigationLink(destination: ChildManageProfilesView(playlistId: pid)) {
                                ChildManageProfilesRow()
                            }
                            #if os(iOS)
                            .buttonStyle(PressableButtonStyle())
                            #endif
                        }
                        .listRowBackground(Color.cardBackground)
                        #if os(iOS)
                        .listSectionSeparator(.hidden)
                        #endif
                    }
                    } // end of the root sections (not searching)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                #if os(iOS)
                // Phase 3 (Logan 2026-09-18): floating tab bar parity -
                // content runs under the bar, the bar tucks away on scroll,
                // and the last row clears it.
                .settingsPhoneTabBarChrome()
                #endif
                // v1.6.8 fix: SwiftUI's List on Mac Catalyst (and to a
                // lesser extent iPad) caches cell content rendering at
                // the UIKit (UITableView) layer. When the theme
                // changes, parent view body re-evaluation isn't enough
                // to force every cell, particularly section headers,
                // footers, and `SettingsRow` subtitle text, to pick
                // up the new accent-derived `Color.textSecondary` /
                // `.textTertiary`. Keying the List's identity on the
                // active theme name forces a full teardown + rebuild
                // on theme switches, guaranteeing every cell renders
                // with the new palette. Trade-off is scroll position
                // resets to top, which is acceptable for Settings.
                .id("settings-list-\(theme.selectedTheme.rawValue)-\(theme.useCustomAccent ? theme.customAccentHex : "preset")-\(theme.selectedTheme == .custom ? theme.customThemeHex : "")")
                #if os(iOS)
                // Tapping the Settings tab while already at its root scrolls
                // the list back to the top. A pushed page pops instead - that
                // is UIKit's own re-tap behaviour on the NavigationStack, and
                // this arm stays out of its way by checking phonePath.
                .onReceive(
                    NotificationCenter.default.publisher(for: .aerioTabReselected)
                ) { note in
                    guard (note.userInfo?["tab"] as? String) == AppTab.settings.rawValue,
                          phonePath.isEmpty else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        rootProxy.scrollTo("settings.top", anchor: .top)
                    }
                }
                .onChange(of: phoneScrollToPlaylistsToken) { _, _ in
                    // Playlists is the first section, directly under the
                    // top anchor.
                    withAnimation(.easeInOut(duration: 0.25)) {
                        rootProxy.scrollTo("settings.top", anchor: .top)
                    }
                }
                #endif
                }
                #endif
            }
            #if os(iOS)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            // iPhone Duo vertical bar: the Control-a-TV item comes from
            // settingsPhoneTabBarChrome, like every pushed Settings page.
            .aerioTrimsLargeTitleGapInVerticalBar()
            #endif
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #if os(iOS)
            // Value-based routes exist on iPhone purely for the
            // `aerio://settings/<page>` deep link; the visible rows still
            // push their destinations directly.
            .navigationDestination(for: SettingsRoute.self) { route in
                if !allowed(route) {
                    // Not for this role (a Child): back to the Settings root.
                    Color.clear.onAppear {
                        debugLog("SettingsView: route \(route) is hidden for this profile; popping to root")
                        phonePath = NavigationPath()
                    }
                } else {
                switch route {
                case .category(.manageProfiles):
                    if let pid = childPlaylistId { ChildManageProfilesView(playlistId: pid) }
                case .category(.liveTV):         LiveTVSettingsView()
                case .category(.player):         PlayerSettingsView()
                case .category(.moviesTV):       MoviesTVSettingsView()
                case .category(.dvr):            DVRSettingsView()
                case .category(.appearance):     AppearanceSettingsView()
                case .category(.general):        GeneralSettingsView()
                case .category(.recommended):    RecommendedSettingsView()
                case .category(.sync):           SyncSettingsView()
                case .category(.syncCategories): SyncCategoriesSettingsView()
                case .category(.developer):      DeveloperSettingsView()
                case .category(.about):          AboutSettingsView()
                case .server(let id):
                    if let server = servers.first(where: { $0.id == id }) {
                        ServerDetailView(server: server)
                    }
                // Playlists is the root itself; Remote Control is tvOS-only;
                // Edit is a sheet here; search is the root's own field.
                case .category(.playlists), .category(.remoteControl),
                     .category(.search), .editServer:
                    // Nothing should push these on iOS. If something does,
                    // log it and pop straight back rather than sit on a
                    // blank page.
                    Color.clear.onAppear {
                        debugLog("SettingsView: route \(route) has no iPhone screen; popping to root")
                        phonePath = NavigationPath()
                    }
                }
                }
            }
            #endif
            #if os(tvOS)
            .navigationDestination(for: SettingsRoute.self) { route in
                Group {
                if !allowed(route) {
                    // Not for this role (a Child): back to the Settings root.
                    Color.clear.onAppear { navPath = NavigationPath() }
                } else {
                switch route {
                case .category(.manageProfiles):
                    if let pid = childPlaylistId { ChildManageProfilesView(playlistId: pid) }
                case .category(.liveTV):         LiveTVSettingsView()
                case .category(.player):         PlayerSettingsView()
                case .category(.moviesTV):       MoviesTVSettingsView()
                case .category(.dvr):            DVRSettingsView()
                case .category(.appearance):     AppearanceSettingsView()
                case .category(.general):        GeneralSettingsView()
                case .category(.recommended):    RecommendedSettingsView()
                case .category(.remoteControl):  RemoteControlSettingsView()
                case .category(.sync):           SyncSettingsView()
                case .category(.syncCategories): SyncCategoriesSettingsView()
                case .category(.developer):      DeveloperSettingsView()
                case .category(.about):          AboutSettingsView()
                // Pane hosts; nothing pushes these.
                case .category(.playlists), .category(.search):
                    EmptyView()
                case .editServer(let id):
                    // The route carries the server id, so editing the SAME
                    // server twice in a row just pushes a fresh route value.
                    if let server = servers.first(where: { $0.id == id }) {
                        EditServerPage(server: server)
                    }
                case .server:
                    // Rail/sidebar target; ServerDetailView remains a
                    // classic push today.
                    EmptyView()
                }
                }
            }
            .settingsPushLog("route \(route)")
            }
            #endif
            #if os(iOS)
            .sheet(isPresented: $showSetUpTv) {
                SetUpTvView { showSetUpTv = false }
            }
            #endif
            #if os(tvOS)
            // Full-screen page on Apple TV: the phone sheet (grabber,
            // narrow column) opened with focus nil and its buttons below
            // the fold (tvOS review 2026-11-05).
            .fullScreenCover(isPresented: $showAddServer) {
                NavigationStack { AddServerView(onSave: { _ in }) }
                    .settingsSheetLog("Add Playlist")
            }
            #else
            .sheet(isPresented: $showAddServer) {
                NavigationStack { AddServerView(onSave: { _ in }) }
                    .padFittedFormSheet()
                    .settingsSheetLog("Add Playlist")
                    .overlay(alignment: .top) {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .frame(width: 36, height: 5)
                            .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
            }
            #endif
            .alert(deleteDeviceCount > 0 ? PlaylistDeleteCopy.title(serverToDelete?.name ?? "") : "Delete Playlist?",
                   isPresented: $showDeleteAlert) {
                if deleteDeviceCount > 0 {
                    // Recordings saved on this device came from it (owner 2026-11-12).
                    Button(PlaylistDeleteCopy.keepRecordings) { deleteServer(keepRecordings: true) }
                    Button(PlaylistDeleteCopy.deleteRecordings, role: .destructive) { deleteServer(keepRecordings: false) }
                    Button(PlaylistDeleteCopy.cancel, role: .cancel) {}
                } else {
                    Button("Delete", role: .destructive) { deleteServer(keepRecordings: true) }
                    Button("Cancel", role: .cancel) {}
                }
            } message: {
                Text(deleteDeviceCount > 0 ? PlaylistDeleteCopy.body(recordings: deleteDeviceCount)
                     : "This will remove \"\(serverToDelete?.name ?? "this playlist")\" from the app. Your server data will not be affected.")
            }
            #if !os(tvOS)
            .sheet(item: $serverToEdit) { server in
                EditServerSheet(server: server)
            }
            #endif
    }

    // MARK: - Settings search

    /// True while the search field (iPhone, iPad) has text. Never for a Child.
    private var isSearchingSettings: Bool {
        !isChild && !settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Results for the current query: rows this platform shows, on pages the
    /// active profile may open. Set Up a TV is listed only where its row is.
    private var settingsSearchResults: [SettingsSearchEntry] {
        #if os(iOS)
        let canSetUpTv = SetupGate.canSetUpTv(servers.first(where: \.isActive))
        #else
        let canSetUpTv = false
        #endif
        return SettingsSearchIndex.search(settingsQuery, isPageVisible: { shows($0) })
            .filter { $0.id != Self.setUpTvSearchID || canSetUpTv }
    }

    private static let addPlaylistSearchID = SettingsSearchEntry(title: "Add Playlist", page: .playlists).id
    private static let setUpTvSearchID = SettingsSearchEntry(title: "Set Up a TV", page: .playlists).id

    #if os(iOS)
    /// iPhone and narrow iPad: the results section that replaces the root's
    /// sections while the field has text.
    @ViewBuilder
    private var phoneSearchResults: some View {
        let results = settingsSearchResults
        Section {
            if results.isEmpty {
                Text(SettingsSearchIndex.noResults(settingsQuery))
                    .scaledFont(.bodyMedium.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .listRowBackground(Color.cardBackground)
            } else {
                ForEach(results) { entry in
                    Button { openSearchResult(entry) } label: {
                        SettingsSearchResultRow(entry: entry)
                            .settingsRowHitTarget()
                    }
                    .buttonStyle(PressableButtonStyle())
                    .listRowBackground(Color.cardBackground)
                }
            }
        } header: {
            Text("Results")
                .sectionHeaderStyle()
                .id("settings.top")
        }
        .listSectionSeparator(.hidden)
    }

    /// iPad sidebar: the results in place of the category rows.
    @ViewBuilder
    private var padSearchResults: some View {
        let results = settingsSearchResults
        if results.isEmpty {
            Text(SettingsSearchIndex.noResults(settingsQuery))
                .scaledFont(.bodyMedium.subtext())
                .foregroundColor(Color.contrastText(.textTertiary))
                .padding(.horizontal, 14)
                .padding(.top, 8)
        } else {
            ForEach(results) { entry in
                Button { openSearchResult(entry) } label: {
                    SettingsSearchResultRow(entry: entry, subtitleLineLimit: 1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Opens a result's page with the root's own navigation: the sidebar
    /// selection on the iPad split, a push on the single-column list.
    /// Add Playlist and Set Up a TV open their flows directly.
    @MainActor
    private func openSearchResult(_ entry: SettingsSearchEntry) {
        debugLog("SettingsView: search result \(entry.id)")
        if entry.id == Self.addPlaylistSearchID { showAddServer = true; return }
        if entry.id == Self.setUpTvSearchID { showSetUpTv = true; return }
        let dest = entry.page
        if padSplitActive {
            padSelection = .category(dest)
            return
        }
        switch dest {
        case .playlists:
            // The playlists are the root's first section: leave search.
            settingsQuery = ""
            phonePath = NavigationPath()
            phoneScrollToPlaylistsToken += 1
        case .remoteControl, .search, .manageProfiles:
            break
        default:
            phonePath = NavigationPath()
            phonePath.append(SettingsRoute.category(dest))
        }
    }
    #endif

    #if os(tvOS)
    /// Apple TV: a result opens its page in the rail. Sync Categories has no
    /// rail row of its own, so it opens on top of Sync as it does from there.
    /// Add Playlist opens its flow directly.
    @MainActor
    private func openTVSearchResult(_ entry: SettingsSearchEntry) {
        debugLog("SettingsView: search result \(entry.id)")
        if entry.id == Self.addPlaylistSearchID { showAddServer = true; return }
        navPath = NavigationPath()
        switch entry.page {
        case .syncCategories:
            tvSelection = .category(.sync)
            navPath.append(SettingsRoute.category(.syncCategories))
        case .search, .manageProfiles:
            break
        default:
            tvSelection = .category(entry.page)
            tvDetailFocusToken += 1
        }
    }
    #endif

    // MARK: - Root row values

    /// The Sync row's value: the whole page is behind one row now, so the
    /// root still says whether iCloud Sync is on.
    /// The provider label (Android syncProviderLabel): Off, iCloud, Dispatcharr, or both.
    private var syncValueLabel: String {
        switch (iCloudSyncEnabled, dispatcharrSyncEnabled) {
        case (true, true): return "iCloud and Dispatcharr"
        case (true, false): return "iCloud"
        case (false, true): return "Dispatcharr"
        case (false, false): return "Off"
        }
    }

    // MARK: - Active Server

    // Callers: the tvOS row's long-press context menu, and (iOS,
    // 2026-09-18) the radio button at the head of each playlist row.
    // The detail page's Set Active row uses the same shared routine.
    private func setActiveServer(_ server: ServerConnection) {
        // Delegates to the shared routine (ServerDetailView.swift) so the
        // root activation and the detail page's Set Active row stay in
        // lockstep (GH #22 stop-old-source behavior included).
        performSetActiveServer(server, servers: Array(servers), modelContext: modelContext)
    }

    // Reorder helpers removed 2026-09-18 with alphabetical
    // presentation; `sortOrder` stays in the model and in sync.

    // MARK: - iPad split root (Phase 4, plan A2)

    #if os(iOS)
    /// Carries the current page across a single-list <-> split
    /// transition (rotation, Split View drag, Stage Manager resize).
    ///
    /// `padSelection` is plain @State on SettingsView, which stays
    /// mounted through the transition, so the sidebar selection survives
    /// by itself. What needs help is the OTHER direction of the same
    /// idea: when two panes collapse to one list, the page the user was
    /// reading has to become a push, and when the list expands back it
    /// has to become the sidebar selection again.
    @MainActor
    private func handleSplitChange(toSplit nowSplit: Bool) {
        padSplitActive = nowSplit
        let root = SettingsRoute.category(.playlists)
        if nowSplit {
            // List -> split. Nothing to do beyond clearing the push: the
            // selection we are about to show is already in padSelection
            // (seeded below on the way down, or left from the last time
            // the window was wide).
            phonePath = NavigationPath()
        } else {
            // Split -> list. Push the pane the user was on so the page
            // does not vanish under them; Playlists IS the list root, so
            // it pushes nothing.
            phonePath = NavigationPath()
            if let selection = padSelection, selection != root {
                phonePath.append(selection)
            }
        }
    }

    private func padSplitRoot(availableWidth: CGFloat) -> some View {
        // Hand-rolled split (plan A2 risk R4 fallback): NavigationSplitView
        // on the iOS 27 SDK proposes the SCREEN width to its detail column
        // inside a TabView, so List-backed panes overflowed the column and
        // clipped at the right edge (verified on the iPad Pro; a frame cap
        // and spacer centering both failed the same way). The HStack gives
        // the detail column its true width, like the tvOS rail.
        HStack(spacing: 0) {
            padSidebar
                // Phase 2: 280 pt from 600 to 839, 320 pt at 840 and up
                // (was a flat 340). Matches the Android tablet rail.
                .frame(width: SettingsMetrics.sidebarWidth(forAvailableWidth: availableWidth))
            NavigationStack {
                padDetail(for: effectivePadSelection)
                    // Readable-width cap, centered, reusing the tvOS
                    // reading column. Panes narrower than the cap simply
                    // fill, so 600 to 839 pt is unaffected.
                    .frame(maxWidth: SettingsMetrics.padDetailContentCap)
                    .frame(maxWidth: .infinity)
                    .background(Color.appBackground.ignoresSafeArea())
            }
            // Rekey the stack on selection change so pages pushed from a
            // pane (playlist detail, Sync Categories) pop when the user
            // picks another sidebar item; otherwise the push stays on top
            // of the swapped pane (observed on device).
            .id(padSelection)
        }
        .background(Color.appBackground.ignoresSafeArea())
        // Presentations duplicated from the iPhone chain (only one idiom
        // branch is mounted, so they never double-present).
        .sheet(isPresented: $showAddServer) {
            NavigationStack { AddServerView(onSave: { _ in }) }
                .padFittedFormSheet()
        }
        .sheet(isPresented: $showSetUpTv) {
            SetUpTvView { showSetUpTv = false }
        }
        .sheet(item: $serverToEdit) { server in
            EditServerSheet(server: server)
        }
        .alert(deleteDeviceCount > 0 ? PlaylistDeleteCopy.title(serverToDelete?.name ?? "") : "Delete Playlist?",
               isPresented: $showDeleteAlert) {
            if deleteDeviceCount > 0 {
                // Recordings saved on this device came from it (owner 2026-11-12).
                Button(PlaylistDeleteCopy.keepRecordings) { deleteServer(keepRecordings: true) }
                Button(PlaylistDeleteCopy.deleteRecordings, role: .destructive) { deleteServer(keepRecordings: false) }
                Button(PlaylistDeleteCopy.cancel, role: .cancel) {}
            } else {
                Button("Delete", role: .destructive) { deleteServer(keepRecordings: true) }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            Text(deleteDeviceCount > 0 ? PlaylistDeleteCopy.body(recordings: deleteDeviceCount)
                 : "This will remove \"\(serverToDelete?.name ?? "this playlist")\" from the app. Your server data will not be affected.")
        }
    }

    /// The pane to show: the selection, or a Child's root when it may not see it.
    private var effectivePadSelection: SettingsRoute {
        let sel = padSelection ?? (isChild ? Self.childRoot : .category(.playlists))
        return allowed(sel) ? sel : Self.childRoot
    }

    /// Sidebar: Playlists as an ordinary item (matching the tvOS rail
    /// ruling of 2026-08-04 and Android tablet, superseding the Rev 2
    /// embed-playlist-rows design), then the categories in the frozen
    /// order. Remote Control stays tvOS-only.
    /// One sidebar row. Phase 2 (2026-09-17, Logan): the selected row is
    /// a FAINT tonal tint, matching the Android tablet sidebar, not the
    /// old solid accent block with white text. The fill is the live
    /// ThemeManager accent at low opacity so it follows the chosen
    /// theme, the title stays textPrimary and the subtitle keeps its
    /// ordinary color, the icon is unchanged, and there is no border or
    /// ring. Same corner radius as before.
    private func padSidebarRow(_ dest: SettingsDestination, icon: String,
                               iconColor: Color, title: String,
                               subtitle: String?) -> some View {
        let selected = padSelection == .category(dest)
        return Button {
            padSelection = .category(dest)
        } label: {
            SettingsRow(icon: icon, iconColor: iconColor,
                        title: title, subtitle: subtitle,
                        subtitleLineLimit: 1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? theme.accent.opacity(Self.padSidebarSelectionOpacity)
                                   : Color.clear))
                // An unselected row's clear fill is not hit-tested: without
                // this only its icon and text took a tap (owner 2026-11-13).
                // No margin: these rows are stacked in a scroll view.
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var padSidebar: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings")
                    .scaledFont(.title2.weight(.bold))
                    .foregroundColor(.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)

                // No Set up a TV banner here: on iPad the dock card above
                // the tab pill is always visible on the Settings tab, so a
                // sidebar copy rendered the same offer twice (Android tablet
                // shows only the dock card).

                // Settings search: while the field has text the sidebar
                // lists the results; picking one opens its page in the
                // detail pane and the results stay for the next pick.
                if !isChild {
                    SettingsSearchField(text: $settingsQuery)
                        .padding(.horizontal, 2)
                        .padding(.bottom, 12)
                }
                if isSearchingSettings {
                    padSearchResults
                } else {
                if !isChild {
                padSidebarRow(.playlists, icon: "rectangle.stack.fill", iconColor: .accentPrimary,
                              title: "Playlists",
                              subtitle: servers.first(where: { $0.isActive })?.name)
                }

                Text("App")
                    .scaledFont(.title3.weight(.semibold))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .padding(.horizontal, 14)
                    .padding(.top, 18)
                    .padding(.bottom, 6)

                padSidebarRow(.liveTV, icon: "tv.fill", iconColor: .accentPrimary,
                              title: "Live TV", subtitle: "Guide, groups, badges, colors")
                padSidebarRow(.player, icon: "play.rectangle.fill", iconColor: .accentPrimary,
                              title: "Player", subtitle: "Info card, rewind, gestures, multiview")
                if shows(.moviesTV) {
                    padSidebarRow(.moviesTV, icon: "film.fill", iconColor: .accentPrimary,
                                  title: "Movies & TV Shows", subtitle: "Library refresh, posters")
                }
                if shows(.dvr) {
                    padSidebarRow(.dvr, icon: "record.circle", iconColor: .red,
                                  title: "DVR", subtitle: "Recordings, buffers, storage")
                }

                Text("Device")
                    .scaledFont(.title3.weight(.semibold))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .padding(.horizontal, 14)
                    .padding(.top, 18)
                    .padding(.bottom, 6)

                padSidebarRow(.appearance, icon: "paintbrush.fill", iconColor: .accentPrimary,
                              title: "Appearance", subtitle: "Theme, text size, time format")
                if shows(.general) {
                    padSidebarRow(.general, icon: "switch.2", iconColor: .accentPrimary,
                                  title: "General", subtitle: "Startup, refresh, network")
                }
                if shows(.recommended) {
                    padSidebarRow(.recommended, icon: "wand.and.stars", iconColor: .accentPrimary,
                                  title: "Recommended Settings", subtitle: RecommendedSettingsView.rowSubtitle)
                }
                if shows(.sync) {
                    padSidebarRow(.sync, icon: "icloud.fill", iconColor: .accentPrimary,
                                  title: "Sync", subtitle: syncValueLabel)
                }

                Divider()
                    .background(Color.borderSubtle)
                    .padding(.vertical, 12)

                if shows(.developer) {
                    padSidebarRow(.developer, icon: "ladybug.fill", iconColor: .accentSecondary,
                                  title: "Developer", subtitle: "Debug logging & diagnostics")
                }
                padSidebarRow(.about, icon: "info.circle.fill", iconColor: .accentPrimary,
                              title: "About", subtitle: AboutInfo.version)
                if isChild {
                    padSidebarRow(.manageProfiles, icon: "person.2.badge.gearshape", iconColor: .accentPrimary,
                                  title: "Manage Profiles", subtitle: PinCopy.manageProfilesRow)
                }
                } // end of the sidebar rows (not searching)
            }
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 24)
        }
        // Logan's ruling 2026-08-04: no gray panel behind the sidebar.
        // Plain scrollable column on the app background, with a hairline
        // break at the trailing edge marking where the sidebar ends.
        .background(Color.appBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.borderSubtle)
                .frame(width: 1)
                .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func padDetail(for route: SettingsRoute) -> some View {
        switch route {
        case .category(.manageProfiles):
            if let pid = childPlaylistId { ChildManageProfilesView(playlistId: pid) } else { Color.appBackground }
        case .category(.playlists):      padPlaylistsPane
        case .category(.liveTV):         LiveTVSettingsView()
        case .category(.player):         PlayerSettingsView()
        case .category(.moviesTV):       MoviesTVSettingsView()
        case .category(.dvr):            DVRSettingsView()
        case .category(.appearance):     AppearanceSettingsView()
        case .category(.general):        GeneralSettingsView()
        case .category(.recommended):    RecommendedSettingsView()
        case .category(.sync):           SyncSettingsView()
        case .category(.syncCategories): SyncCategoriesSettingsView()
        case .category(.developer):      DeveloperSettingsView()
        case .category(.about):          AboutSettingsView()
        case .server(let id):
            if let server = servers.first(where: { $0.id == id }) {
                ServerDetailView(server: server)
            } else {
                Color.appBackground
            }
        case .category(.remoteControl), .category(.search), .editServer:
            // RemoteControlSettingsView is tvOS-only; search lives in the
            // sidebar; the pushes never target a pane.
            Color.appBackground
        }
    }

    /// Playlists pane: the iPhone root's playlist section as a detail
    /// page. Rows push ServerDetailView on the detail stack.
    private var padPlaylistsPane: some View {
        List {
            Section {
                if servers.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "list.and.film")
                                .scaledFont(.system(size: 28))
                                .foregroundColor(Color.contrastText(.textTertiary))
                            Text("No playlists added")
                                .scaledFont(.bodyMedium.subtext())
                                .foregroundColor(Color.contrastText(.textTertiary))
                        }
                        Spacer()
                    }
                    .padding(.vertical, 20)
                    .listRowBackground(Color.cardBackground)
                } else {
                    ForEach(sortedServers) { server in
                        NavigationLink(destination: ServerDetailView(server: server)) {
                            ServerListRow(server: server,
                                          onActivate: { setActiveServer(server) })
                        }
                        .buttonStyle(PressableButtonStyle())
                        .listRowBackground(Color.cardBackground)
                        .contextMenu {
                            Button { serverToEdit = server } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                serverToDelete = server
                                deleteDeviceCount = PlaylistLockdown.deviceRecordings(server, in: modelContext).count
                                showDeleteAlert = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }

                Button {
                    showAddServer = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .scaledFont(.system(size: 20))
                            .foregroundStyle(LinearGradient.accentGradient)
                        Text("Add Playlist")
                            .scaledFont(.bodyMedium)
                            .foregroundColor(Color.contrastText(.accentPrimary))
                    }
                    // The whole row, not just the icon and text (owner 2026-11-13).
                    .settingsRowHitTarget()
                }
                .buttonStyle(PressableButtonStyle())
                .listRowBackground(Color.cardBackground)
            } footer: {
                if !servers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        // Phase 3 item 5: same one-line hint as the phone
                        // and the TV, and the same string as Android.
                        Label(Self.playlistFooterHint, systemImage: "list.bullet")
                            .scaledFont(.labelSmall.subtext())
                            .foregroundColor(Color.contrastText(.textTertiary))
                    }
                    .padding(.top, 4)
                }
            }
            // Set up another device: its own card under the Playlists card and
            // its hint, no header, as on the phone (owner 2026-11-13).
            if SetupGate.canSetUpTv(servers.first(where: \.isActive)) {
                Section {
                    SetUpTvSettingsRow(subtitle: SetUpTvSettingsRow.listSubtitle) { showSetUpTv = true }
                        .listRowBackground(Color.cardBackground)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .navigationTitle("Playlists")
        .navigationBarTitleDisplayMode(.inline)
        // No EditButton: long-press covers edit/delete via the context
        // menu, and the list is presented alphabetically.
    }

    #endif

    // MARK: - tvOS Settings Layout

    #if os(tvOS)
    // MARK: - Phase 3 two-pane root (rail + detail)

    /// Pane selection for the rail. Defaults to Appearance until onAppear
    /// promotes the first playlist (plan: the detail pane is never empty).
    /// A Settings view rebuilt by a TabView remount (tab insert, parked-bar
    /// heal) starts on the page the user had, not Playlists, so the rail
    /// never shows Playlists for a frame before the restore lands.
    @State private var tvSelection: SettingsRoute = TVSettingsNavState.shared.pendingRestoreSelection ?? .category(.playlists)
    /// True while focus is in the detail pane; drives the Menu semantics.
    @State private var tvFocusInDetail = false
    /// Incremented to order the split view to put focus back on the rail.
    @State private var railReturnToken = 0
    /// Incremented to order the split view to move focus into the detail
    /// pane (the deep-link screenshot path).
    @State private var tvDetailFocusToken = 0
    private var tvRailItems: [TVSettingsRailItem] {
        // A Child sees only its sections, then Manage Profiles (follow-up 12).
        allTVRailItems.filter { allowed($0.route) } + (isChild ? [TVSettingsRailItem(
            id: "manage-profiles", route: .category(.manageProfiles), label: "Manage Profiles",
            icon: "person.2.badge.gearshape", iconColor: .accentPrimary, subtitle: PinCopy.manageProfilesRow)] : [])
    }

    private var allTVRailItems: [TVSettingsRailItem] {
        var items: [TVSettingsRailItem] = []
        // Search Settings heads the rail (a Child's rail drops it, allowed()).
        items.append(TVSettingsRailItem(
            id: "search-settings", route: .category(.search), label: "Search Settings",
            icon: "magnifyingglass", iconColor: .accentPrimary, subtitle: "Find any setting"))
        // Playlists is an ordinary tab: its pane lists the playlists like
        // every other category (user ruling 2026-08-04, replacing the
        // short-lived in-rail disclosure group). The subtitle surfaces
        // the active playlist without entering the pane.
        items.append(TVSettingsRailItem(
            id: "playlists",
            route: .category(.playlists),
            label: "Playlists",
            icon: "rectangle.stack.fill",
            iconColor: .accentPrimary,
            subtitle: servers.first(where: { $0.isActive })?.name))
        items.append(TVSettingsRailItem(
            id: "live-tv", route: .category(.liveTV), label: "Live TV",
            icon: "tv.fill", iconColor: .accentPrimary, subtitle: "Guide, groups, badges, colors"))
        items.append(TVSettingsRailItem(
            id: "player", route: .category(.player), label: "Player",
            icon: "play.rectangle.fill", iconColor: .accentPrimary, subtitle: "Info card, rewind, gestures, multiview"))
        items.append(TVSettingsRailItem(
            id: "movies-tv", route: .category(.moviesTV), label: "Movies & TV Shows",
            icon: "film.fill", iconColor: .accentPrimary, subtitle: "Library refresh, posters"))
        items.append(TVSettingsRailItem(
            id: "dvr", route: .category(.dvr), label: "DVR",
            icon: "record.circle", iconColor: .red, subtitle: "Recordings, buffers, storage"))
        items.append(TVSettingsRailItem(
            id: "appearance", route: .category(.appearance), label: "Appearance",
            icon: "paintbrush.fill", iconColor: .accentPrimary, subtitle: "Theme, text size, time format"))
        items.append(TVSettingsRailItem(
            id: "general", route: .category(.general), label: "General",
            icon: "switch.2", iconColor: .accentPrimary, subtitle: "Startup, refresh, network"))
        items.append(TVSettingsRailItem(
            id: "recommended", route: .category(.recommended), label: "Recommended Settings",
            icon: "wand.and.stars", iconColor: .accentPrimary, subtitle: RecommendedSettingsView.rowSubtitle))
        // Remote Control (#195/#196): live now that the player executor,
        // overlays, and guide dispatch all run the map.
        items.append(TVSettingsRailItem(
            id: "remote-control", route: .category(.remoteControl), label: "Remote Control",
            icon: "av.remote", iconColor: .accentPrimary, subtitle: "Customize remote buttons"))
        items.append(TVSettingsRailItem(
            id: "sync", route: .category(.sync), label: "Sync",
            icon: "icloud.fill", iconColor: .accentPrimary, subtitle: syncValueLabel))
        items.append(TVSettingsRailItem(
            id: "developer", route: .category(.developer), label: "Developer",
            icon: "ladybug.fill", iconColor: .accentSecondary, subtitle: "Debug logging & diagnostics"))
        items.append(TVSettingsRailItem(
            id: "about", route: .category(.about), label: "About",
            icon: "info.circle.fill", iconColor: .accentPrimary, subtitle: AboutInfo.version))
        return items
    }

    private var tvSplitRoot: some View {
        TVSettingsSplitView(
            items: tvRailItems,
            selection: $tvSelection,
            focusInDetail: $tvFocusInDetail,
            railReturnToken: railReturnToken,
            detailFocusToken: tvDetailFocusToken
        ) { route in
            tvDetailPane(for: route)
        }
    }

    @ViewBuilder
    private func tvDetailPane(for route: SettingsRoute) -> some View {
        tvDetailPaneContent(for: route)
            .settingsLogPage("pane \(route)")
    }

    @ViewBuilder
    private func tvDetailPaneContent(for requested: SettingsRoute) -> some View {
        let route = allowed(requested) ? requested : Self.childRoot
        switch route {
        case .category(.manageProfiles):
            if let pid = childPlaylistId { ChildManageProfilesView(playlistId: pid) } else { Color.appBackground }
        case .server(let id):
            if let server = servers.first(where: { $0.id == id }) {
                ServerDetailView(server: server)
            } else {
                // Playlist was deleted out from under the selection.
                Color.appBackground
            }
        case .category(.playlists):      tvPlaylistsPane
        case .category(.liveTV):         LiveTVSettingsView()
        case .category(.player):         PlayerSettingsView()
        case .category(.moviesTV):       MoviesTVSettingsView()
        case .category(.dvr):            DVRSettingsView()
        case .category(.appearance):     AppearanceSettingsView()
        case .category(.general):        GeneralSettingsView()
        case .category(.recommended):    RecommendedSettingsView()
        case .category(.remoteControl):  RemoteControlSettingsView()
        case .category(.sync):           SyncSettingsView()
        case .category(.syncCategories): SyncCategoriesSettingsView()
        case .category(.developer):      DeveloperSettingsView()
        case .category(.about):          AboutSettingsView()
        case .category(.search):
            TVSettingsSearchPane(query: $settingsQuery,
                                 isPageVisible: { shows($0) },
                                 onSelect: { openTVSearchResult($0) })
        case .editServer: Color.appBackground
        }
    }

    /// The Playlists pane: the legacy root's playlist section as a detail
    /// pane. Rows push ServerDetailView (classic push); the long-press
    /// context menu keeps switch/reorder/edit/delete.
    private var tvPlaylistsPane: some View {
        TVSettingsPane(spacing: 8) {
            if servers.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "list.and.film")
                            .scaledFont(.system(size: 36))
                            .foregroundColor(Color.contrastText(.textSecondary))
                        Text("No playlists added")
                            .scaledFont(.bodyMedium.subtext())
                            .foregroundColor(Color.contrastText(.textSecondary))
                    }
                    Spacer()
                }
                .padding(.vertical, 28)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.cardBackground))
            } else {
                ForEach(sortedServers) { server in
                    TVSettingsNavRow(destination: ServerDetailView(server: server).trackedAsClassicSettingsChild("Playlist Detail \(server.name)"),
                                     logTitle: server.name) {
                        ServerListRow(server: server)
                    }
                    .contextMenu {
                        if servers.count > 1 {
                            Button {
                                setActiveServer(server)
                            } label: {
                                if server.isActive {
                                    Label("Active Playlist", systemImage: "checkmark.circle.fill")
                                } else {
                                    Label("Use This Playlist", systemImage: "checkmark.circle")
                                }
                            }
                            .disabled(server.isActive)
                        }
                        Button { navPath.append(SettingsRoute.editServer(server.id)) } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            serverToDelete = server
                            deleteDeviceCount = PlaylistLockdown.deviceRecordings(server, in: modelContext).count
                            showDeleteAlert = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            TVSettingsActionRow(icon: "plus.circle.fill",
                                label: "Add Playlist",
                                isAccent: true) {
                showAddServer = true
            }
            if !servers.isEmpty {
                // Phase 3 item 5: the TV gets the same sentence as the
                // phone and the iPad. Long press still opens the
                // reorder / edit / delete menu; it is no longer the
                // only way to switch the active playlist, so it is no
                // longer what the hint has to teach.
                // Phase 3 item 10: plain sentence, no leading list
                // glyph (it read as a stray icon under the list).
                // The dim footer style and inset of every Apple TV footer.
                Text(Self.playlistFooterHint)
                    .settingsFooterStyle()
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            }
        }
    }

    #endif
}

#if os(tvOS)
/// A URL surfaced on tvOS as a scannable QR (Android parity:
/// TvQrLinkDialog). Non-nil state presents the sheet.
#endif

// MARK: - tvOS Settings Row Components

#if os(tvOS)
/// NavigationLink wrapper that shows the teal-tinted card highlight on focus
/// instead of the system white row highlight.
/// NavigationLink row with teal card highlight on focus.
/// Uses .plain buttonStyle so the tvOS focus engine registers the link as focusable.
///
/// Internal (not private) so DVR / Developer / Appearance settings pages
/// can reuse the same focus treatment for uniform tvOS UI.
#endif  // Phase 1 split: closes a block that spanned the extraction cut

#if os(tvOS)
/// What MainTabView's tab latch needs to know about the Settings tab
/// (Logan 2026-11-05, "just add the tabs when done adding the playlist").
/// Inserting a DVR / Movies / TV Shows tab rebuilds SettingsView (measured
/// on the tvOS simulator: the rail resets to Playlists and a pushed page
/// pops about 1 s later, Tab.hidden is unavailable on tvOS). The latch
/// therefore inserts only while the tab is `isShallow` (root rail or the
/// Playlists page, nothing pushed, no Add Playlist flow up), arms a restore
/// first, and the rebuilt SettingsView consumes it on its first mount so
/// the user lands where the flow left them with focus on a real row.
@MainActor
final class TVSettingsNavState: ObservableObject {
    static let shared = TVSettingsNavState()

    struct Restore {
        let selection: SettingsRoute
        let focusInPanes: Bool
        let focusInDetail: Bool
        /// Only a freshly mounted SettingsView may consume it (the TabView
        /// remount case); the view that is about to be torn down must not.
        let mountOnly: Bool
    }

    /// Root rail or the Playlists page, nothing pushed, no flow presented.
    @Published private(set) var isShallow = true
    /// Bumped with every armed restore so a SettingsView that survives the
    /// insert applies it too (a rebuilt one applies it on mount).
    @Published private(set) var restoreToken = 0
    private(set) var selection: SettingsRoute = .category(.playlists)
    private(set) var focusInDetail = false
    /// Focus is inside the rail or the detail pane (not on the tab bar).
    /// Written by TVSettingsSplitView from its pane focus.
    var focusInPanes = false
    /// The rail row that has focus, nil when focus is off the rail. The
    /// selection follows it 150 ms later (TVSettingsSplitView's debounce),
    /// so a restore armed inside that window would put back the row before
    /// (simulator trace 2026-11-13 11:20:07: focus on Player, restore armed
    /// Live TV). Written by TVSettingsSplitView.
    var railFocus: SettingsRoute?
    /// True while an applied restore waits to place focus: rail focus moves
    /// in that window do not change the selection.
    var holdsSelection = false
    /// The held restore returns focus to the rail, so a rail row the engine
    /// picks is moved to the selection's row at once.
    var holdReturnsToRail = false
    private var pending: Restore?

    func update(selection: SettingsRoute, isPushed: Bool, isPresentingFlow: Bool, focusInDetail: Bool) {
        self.selection = selection
        self.focusInDetail = focusInDetail
        let shallow = !isPushed && !isPresentingFlow && selection == .category(.playlists)
        if shallow != isShallow {
            SettingsFocusLog.log("nav state shallow=\(shallow) (selection \(selection) pushed=\(isPushed) flow=\(isPresentingFlow))")
            isShallow = shallow
        }
    }

    /// Called by the latch right before it inserts a tab while Settings is
    /// selected. Dropped if no rebuild consumes it within 2 s.
    func armRestore(mountOnly: Bool = false) {
        let restore = Restore(selection: railFocus ?? selection, focusInPanes: focusInPanes,
                              focusInDetail: focusInDetail, mountOnly: mountOnly)
        pending = restore
        SettingsFocusLog.log("restore armed: \(restore.selection) panes=\(restore.focusInPanes) detail=\(restore.focusInDetail) mountOnly=\(mountOnly)")
        if !mountOnly { restoreToken += 1 }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if pending != nil {
                SettingsFocusLog.log("restore dropped: no rebuild consumed it")
                pending = nil
            }
        }
    }

    /// The page an armed restore will put back (read when a Settings view is built).
    var pendingRestoreSelection: SettingsRoute? { pending?.selection }

    func takeRestore(onMount: Bool) -> Restore? {
        guard let restore = pending, onMount || !restore.mountOnly else { return nil }
        pending = nil
        return restore
    }
}
#endif

#if os(iOS)
/// Presents Edit Playlist through SettingsView's root `serverToEdit` sheet.
struct EditPlaylistAction {
    let present: (ServerConnection) -> Void
    func callAsFunction(_ server: ServerConnection) { present(server) }
}

extension EnvironmentValues {
    @Entry var editPlaylist: EditPlaylistAction? = nil
}
#endif

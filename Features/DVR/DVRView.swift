import SwiftUI
import SwiftData

// MARK: - DVR tab

/// Every list the DVR tab shows, built once per input change
/// (jonzey231/AerioTV#127). See `DVRView.refreshDerived()`.
struct DVRDerived {
    var visible: [Recording] = []
    var savedOnDevice: [Recording] = []
    var recordingNow: [Recording] = []
    var scheduled: [Recording] = []
    var completed: [Recording] = []
    var library: [Recording] = []
    var kindsPresent: [DVRContentKind] = []
    var channelNames: [String] = []
    var filteredLibrary: [Recording] = []
    var railLetters: Set<String> = []
    var recent: [Recording] = []
    var continueWatching: [Recording] = []
    var heroRecording: Recording?
    var heroPages: [Recording] = []
}

/// Media-center DVR tab (2026-09-05): hero for the recording in progress
/// (or the newest resumable recording), Recording Now / Scheduled /
/// Recent shelves, then every recording as 16:9 cards behind content-type
/// pills (Movies, TV Shows, Sports) and a sort circle. Same scaffold and
/// focus rules as the Movies and TV Shows tabs.
struct DVRView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Recording.createdAt, order: .reverse) private var allRecordings: [Recording]
    @Query private var servers: [ServerConnection]
    @StateObject private var coordinator = RecordingCoordinator.shared
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var art = DVRArtResolver.shared
    @ObservedObject private var playerSession = PlayerSession.shared
    @Binding var isPlaying: Bool
    var isSelected: Bool = true

    enum SortOrder: String, CaseIterable {
        case newest, oldest, title, channel
        var label: String {
            switch self {
            case .newest:  return "Newest First"
            case .oldest:  return "Oldest First"
            case .title:   return "Title A to Z"
            case .channel: return "Channel"
            }
        }
    }

    // Title A to Z by default: the library has an alphabet rail (Logan
    // 2026-09-06). A stored choice still wins.
    @AppStorage("dvrSortOrder") private var sortOrderRaw = SortOrder.title.rawValue
    private var sortOrder: SortOrder { SortOrder(rawValue: sortOrderRaw) ?? .title }
    @State private var selectedKind: DVRContentKind?
    @State private var showSortMenu = false
    // Search and Filter beside Sort, like Movies and TV Shows (Logan
    // 2026-09-10, all platforms): search matches title, subtitle and
    // description; Filter hides channels (HiddenGroupsStore "hiddenDvrChannels").
    @State private var searchText = ""
    @State private var showSearchField = false
    @State private var searchFieldFocused = false
    @State private var hiddenChannels: Set<String> = HiddenGroupsStore.load(forKey: "hiddenDvrChannels")
    @State private var showFilterMenu = false
    @State private var showManageChannels = false
    #if os(iOS)
    @FocusState private var iosSearchFocused: Bool
    #endif

    @State private var playingRecording: PlayingRecording?
    @State private var recordingToDelete: Recording?
    @State private var showDeleteConfirmation = false
    @State private var showDeleteFromServerAlert = false
    /// "Delete from Device" on a SERVER recording that was saved to this
    /// device: removes the local file only, never the server's copy.
    @State private var showDeleteDeviceCopyAlert = false
    @State private var showDownloadConfirmation = false
    #if os(iOS)
    @State private var tabBarTracker = TabBarScrollTracker()
    #endif
    @State private var infoTarget: ProgramInfoTarget?
    /// The short message a tap on a recording with nothing to play shows
    /// for 2.5 s (Android's toast in DvrMediaTabContent.play).
    @State private var playToast: String?

    #if os(tvOS)
    /// "<recording id>|primary | secondary | stop" while a hero button has focus.
    @FocusState private var heroFocus: String?
    @FocusState private var catcherFocused: Bool
    @State private var tvTabBarHidden = false
    /// Read only by the scroll callbacks: kept in the non-observed holder so
    /// a scroll frame or phase change never re-renders the tab (#127).
    private var wantsTabBarHidden: Bool {
        get { scrollNumbers.wantsTabBarHidden }
        nonmutating set { scrollNumbers.wantsTabBarHidden = newValue }
    }
    private var scrollIsIdle: Bool {
        get { scrollNumbers.scrollIsIdle }
        nonmutating set { scrollNumbers.scrollIsIdle = newValue }
    }
    /// Grid card with focus (recording id). Drives the alphabet rail.
    @FocusState private var gridFocus: UUID?
    @FocusState private var railCatcherFocused: Bool
    @State private var railFocusRequest: String?
    @State private var railFocused = false
    @State private var railHideTask: Task<Void, Never>?
    private let railWidth: CGFloat = 72
    private let gridColumns = 5
    private let gridSpacing: CGFloat = 24
    #else
    /// Phone: three posters. iPad: Android tablet MediaPageScaffold
    /// (GridCells.Adaptive(minSize = 120.dp)): as many 2:3 posters as fit at
    /// 120 pt or wider, so landscape is not two stretched 16:9 cards.
    private var gridColumns: Int {
        if isPhone { return 3 }
        guard gridWidth > 0 else { return 2 }
        return max(2, Int((gridWidth + gridSpacing) / (120 + gridSpacing)))
    }
    private var gridSpacing: CGFloat { isPhone ? 8 : 12 }
    @State private var gridWidth: CGFloat = 0
    private let railWidth: CGFloat = 14   // matches Movies (Logan 2026-09-09)
    #endif
    /// Scroll-time numbers read only by the rail jump math, kept OUT of
    /// view state: written on every scroll frame they re-rendered the whole
    /// tab (phone stutter, Logan 2026-09-09; same fix as Movies).
    private final class ScrollNumbers { var lastScrollY: CGFloat = 0; var gridTopVisible: CGFloat = 0; var rowPitch: CGFloat = 0
        /// Phone rail state. Observed ONLY by the rail overlay (DVRPhoneRail),
        /// never by DVRView: flipping it as @State here re-rendered the whole
        /// tab (~25 ms) at every pills crossing (Instruments 2026-09-09).
        let phoneRail = DVRPhoneRailState()
        /// Every list the tab shows, rebuilt only when an input changes
        /// (jonzey231/AerioTV#127): recomputing them on each body pass ran
        /// about 30 passes over every recording per focus move or scroll
        /// frame, a frozen Apple TV 4K (1st generation) at 183 recordings.
        var derived = DVRDerived()
        var derivedKey: Int?
        /// Last grid card with focus, for the rail's exit Right. Not view
        /// state: as @State its write on every grid move was a second body.
        var lastGridFocus: UUID?
        /// The rail park position measured while the rail is hidden; pushed
        /// to `railTop` only while the rail shows (#127: written on every
        /// scroll frame it re-rendered the tab per frame).
        var pendingRailTop: CGFloat?
        var wantsTabBarHidden = false
        var scrollIsIdle = true
    }
    @State private var scrollNumbers = ScrollNumbers()
    private var lastScrollY: CGFloat { scrollNumbers.lastScrollY }
    @State private var scrollPosition = ScrollPosition()
    @State private var railVisible = false
    @State private var railTop: CGFloat?
    private var gridTopVisible: CGFloat { scrollNumbers.gridTopVisible }
    // Row pitch is measured by the first grid cell's onAppear, which fires
    // exactly as the pills scroll off; as @State that write re-rendered the
    // tab at that moment (the DVR "stutter right past the pills", 2026-09-09).
    private var rowPitch: CGFloat { scrollNumbers.rowPitch }
    /// The rail appears only for libraries worth jumping around in.
    private let railMinimumCount = 15
    private let phoneRailMinimumCount = 9

    // MARK: Data

    private var activeServer: ServerConnection? {
        servers.first(where: { $0.isActive }) ?? servers.first
    }

    /// Recordings for the active playlist. A capture running right now is
    /// exempt so the user can always stop it (see MyRecordingsView).
    private var visibleRecordings: [Recording] { derived.visible }
    /// Recordings kept from a deleted playlist (owner 2026-11-12): shown under
    /// every playlist in "Saved on this device", played from their files only.
    private var savedOnDevice: [Recording] { derived.savedOnDevice }
    private var recordingNow: [Recording] { derived.recordingNow }
    private var scheduled: [Recording] { derived.scheduled }
    private var completed: [Recording] { derived.completed }
    /// The library: everything recorded or recording, newest first.
    private var library: [Recording] { derived.library }
    private var kindsPresent: [DVRContentKind] { derived.kindsPresent }
    /// Channels with at least one recording, for the Filter page.
    private var channelNames: [String] { derived.channelNames }
    private var filteredLibrary: [Recording] { derived.filteredLibrary }
    private var recent: [Recording] { derived.recent }
    /// Recording in progress first, else the newest recording with saved
    /// progress, else the newest recording.
    private var heroRecording: Recording? { derived.heroRecording }
    /// Phone deck: recordings in progress first, then finished ones with a
    /// saved position short of the end, newest first.
    private var continueWatching: [Recording] { derived.continueWatching }

    /// The lists as of the last body pass. Body, scroll callbacks and focus
    /// handlers only read this; `refreshDerived()` (top of `body`) rebuilds
    /// it when an input changed.
    private var derived: DVRDerived { scrollNumbers.derived }

    /// Rebuilds the lists when an input changed (jonzey231/AerioTV#127). The
    /// key covers every field the lists, kinds, sort, and hero read, the
    /// active playlist, running captures, the pill, channel filter, search,
    /// sort, resume positions, and a 30 s clock (Recording Now and Scheduled
    /// split on the air time). Written to the non-observed holder, so a
    /// rebuild never schedules another body pass.
    private func refreshDerived() {
        var h = Hasher()
        h.combine(allRecordings.count)
        for r in allRecordings {
            h.combine(r.id); h.combine(r.serverID); h.combine(r.statusRaw); h.combine(r.destinationRaw)
            h.combine(r.scheduledStart); h.combine(r.scheduledEnd)
            h.combine(r.preRollMinutes); h.combine(r.postRollMinutes)
            h.combine(r.programTitle); h.combine(r.channelName); h.combine(r.subTitle)
            h.combine(r.programDescription); h.combine(r.epgCategory)
            h.combine(r.seasonNumber); h.combine(r.episodeNumber)
            h.combine(r.dispatcharrFileURL); h.combine(r.localFilePath)
        }
        let active = activeServer
        h.combine(active?.id); h.combine(active?.dispatcharrCanViewDVR)
        h.combine(Set(coordinator.activeSessions.keys))
        h.combine(selectedKind); h.combine(hiddenChannels); h.combine(searchText); h.combine(sortOrderRaw)
        h.combine(progressByID)
        h.combine(Int(Date().timeIntervalSince1970 / 30))
        let key = h.finalize()
        guard key != scrollNumbers.derivedKey else { return }
        scrollNumbers.derivedKey = key
        scrollNumbers.derived = computeDerived()
    }

    private static let terminalStatuses: [RecordingStatus] =
        [.completed, .stopped, .interrupted, .failed, .cancelled]

    /// The lists, same rules as before #127, built in one pass per input change.
    private func computeDerived() -> DVRDerived {
        var d = DVRDerived()
        func isCapturing(_ r: Recording) -> Bool { coordinator.activeSessions[r.id] != nil }
        if let active = activeServer {
            let sid = active.id.uuidString
            // Dispatcharr 0.30 dvr_access "none": server-side recordings are not
            // listable for this account, but rows fetched while it still had
            // access can be sitting in the local store. Show only what this
            // device recorded itself (plus anything capturing right now, which
            // the user must always be able to stop). UNKNOWN never filters:
            // `dispatcharrCanViewDVR` is true for an unprobed account.
            if !active.dispatcharrCanViewDVR {
                d.visible = allRecordings.filter {
                    isCapturing($0) || ($0.serverID == sid && $0.destination == .local)
                }
            } else {
                d.visible = allRecordings.filter { $0.serverID == sid || isCapturing($0) }
            }
        } else {
            d.visible = allRecordings.filter(isCapturing)
        }
        d.savedOnDevice = allRecordings
            .filter { $0.serverID == PlaylistLockdown.savedOnDeviceServerID
                && ($0.status == .completed || $0.status == .stopped || $0.status == .interrupted) }
            .sorted { $0.effectiveStart > $1.effectiveStart }

        let now = Date()
        func isAiringNow(_ r: Recording) -> Bool { r.effectiveStart <= now && now < r.effectiveEnd }
        d.recordingNow = d.visible.filter {
            !Self.terminalStatuses.contains($0.status) && ($0.status == .recording || isAiringNow($0))
        }
        d.scheduled = d.visible
            .filter { !Self.terminalStatuses.contains($0.status) && $0.status != .recording && !isAiringNow($0) }
            .sorted { $0.effectiveStart < $1.effectiveStart }
        // Finished recordings that can be watched, plus an on-device recording
        // that captured nothing: listed as Failed with its reason in Program
        // Info (owner 2026-11-13, AerioTV for Android parity: otherwise the
        // user just thinks it is missing). Failed server rows and cancelled
        // rows stay out of the library, as on Android.
        d.completed = d.visible.filter {
            $0.status == .completed || $0.status == .stopped || $0.status == .interrupted
                || ($0.status == .failed && $0.destination == .local)
        }
        d.library = d.recordingNow + d.completed

        let kinds = d.library.map { ($0, DVRClassifier.kind(for: $0)) }
        let kindSet = Set(kinds.map(\.1))
        d.kindsPresent = DVRContentKind.allCases.filter { kindSet.contains($0) }
        d.channelNames = Array(Set(d.library.map(\.channelName).filter { !$0.isEmpty }))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        var items = d.library
        if let k = selectedKind { items = kinds.filter { $0.1 == k }.map(\.0) }
        if !hiddenChannels.isEmpty { items = items.filter { !hiddenChannels.contains($0.channelName) } }
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            items = items.filter {
                $0.programTitle.localizedCaseInsensitiveContains(q)
                    || ($0.subTitle ?? "").localizedCaseInsensitiveContains(q)
                    || $0.programDescription.localizedCaseInsensitiveContains(q)
            }
        }
        switch sortOrder {
        case .newest:  items.sort { $0.scheduledStart > $1.scheduledStart }
        case .oldest:  items.sort { $0.scheduledStart < $1.scheduledStart }
        case .title:   items.sort { $0.programTitle.localizedCaseInsensitiveCompare($1.programTitle) == .orderedAscending }
        case .channel: items.sort { ($0.channelName, $0.scheduledStart) < ($1.channelName, $1.scheduledStart) }
        }
        d.filteredLibrary = items
        d.railLetters = Set(items.map { AlphabetRail.bucket(for: $0.programTitle) })

        let doneNewest = d.completed.sorted { $0.scheduledStart > $1.scheduledStart }
        d.recent = Array(doneNewest.prefix(20))
        func partial(_ r: Recording) -> Bool { progressFraction(r) > 0 && progressFraction(r) < 0.97 }
        d.continueWatching = d.recordingNow.sorted { $0.scheduledStart > $1.scheduledStart }
            + doneNewest.filter(partial)
        let acts = actions
        if let live = d.recordingNow.first(where: { acts.canPlay($0) }) ?? d.recordingNow.first {
            d.heroRecording = live
        } else {
            d.heroRecording = doneNewest.first(where: partial) ?? doneNewest.first
        }
        // Hero pages (tvOS): every started-but-unfinished recording (a
        // recording in progress first), the same set the phone deck shows;
        // otherwise the single hero pick.
        d.heroPages = d.continueWatching.count > 1 ? d.continueWatching : (d.heroRecording.map { [$0] } ?? [])
        return d
    }

    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }
    private func clearSearch() {
        searchText = ""
        showSearchField = false
    }

    /// Resume fractions by recording id, refreshed on appear, when the set of
    /// recordings changes, and after playback. Reading WatchProgress inside
    /// the body ran a SwiftData fetch per card per render (dozens per
    /// switch to this tab; the switch visibly lagged, Logan 2026-09-05).
    @State private var progressByID: [UUID: Double] = [:]

    private func progressFraction(_ rec: Recording) -> Double {
        progressByID[rec.id] ?? 0
    }

    private func refreshProgress() {
        var out: [UUID: Double] = [:]
        for rec in visibleRecordings {
            guard let id = rec.watchProgressID ?? (rec.destination == .local ? "local-\(rec.id.uuidString)" : nil),
                  let ms = WatchProgressManager.getResumePosition(vodID: id, serverID: rec.serverID), ms > 0 else { continue }
            // A capture still running has only recorded up to now.
            let total = (rec.status == .recording
                ? min(Date(), rec.effectiveEnd).timeIntervalSince(rec.effectiveStart)
                : rec.shownDurationSeconds) * 1000
            guard total > 0 else { continue }
            out[rec.id] = min(1, Double(ms) / total)
        }
        if out != progressByID { progressByID = out }
    }

    /// Title for the section header above the hero, matching the phone
    /// deck's wording (Logan 2026-09-11).
    private var continueWatchingTitle: String {
        let cw = continueWatching
        return (!cw.isEmpty && cw.allSatisfy(\.isInProgress)) ? "Recording Now" : "Continue Watching"
    }

    /// True when the hero is the Continue Watching hero (a capture running,
    /// or a finished recording with a saved position short of the end)
    /// rather than the library fallback pick (the newest finished
    /// recording), which carries no progress and is never labeled.
    private var heroIsContinueWatching: Bool {
        #if os(tvOS)
        guard let lead = heroPages.first else { return false }
        #else
        guard let lead = heroRecording else { return false }
        #endif
        return continueWatching.contains { $0.id == lead.id }
    }

    private var headers: [String: String] { activeServer?.authHeaders ?? [:] }

    #if os(tvOS)
    /// Hero pages: every started-but-unfinished recording (a recording in
    /// progress first), the same set the phone deck shows; otherwise the
    /// single hero pick. Logan (2026-09-05): DVR on tvOS matches Movies
    /// and TV Shows, whose hero pages through Continue Watching.
    private var heroPages: [Recording] { derived.heroPages }
    /// Page the pager is aligned on; nil = first.
    @State private var heroPageID: String?
    /// Left from the aligned page's first button: the previous page sits
    /// entirely off screen, so the focus engine finds nothing. An 8 pt
    /// catcher at the pager's leading edge takes that hop and hands focus
    /// to the previous page's last button (Logan 2026-09-08).
    @FocusState private var heroBackCatcherFocused: Bool
    private var primaryFocusID: String {
        let pageID = heroPageID ?? heroPages.first.map { "\($0.id)" } ?? ""
        return "\(pageID)|\(heroFirstRole(pageID))"
    }
    /// The role of a hero page's first button (DVRHero.actions): Play, Watch
    /// from Start, or Stop Recording when it has one, else Details. A failed
    /// capture or a file that is gone has no Play, so a hop to "primary"
    /// found nothing and left focus on the invisible catcher above the hero.
    private func heroFirstRole(_ pageID: String) -> String {
        guard let rec = heroPages.first(where: { "\($0.id)" == pageID }) else { return "primary" }
        let hasPrimary = rec.isInProgress ? (actions.canPlay(rec) || actions.canManage(rec)) : actions.canPlay(rec)
        return hasPrimary ? "primary" : "details"
    }
    private func heroPageLabel(_ id: String?) -> String {
        guard let id, let i = heroPages.firstIndex(where: { "\($0.id)" == id }) else { return "nil" }
        return "page\(i + 1)"
    }

    /// Same focus-driven pager as the Movies hero (no ScrollView: the focus
    /// engine's scroll-to-visible fought view-aligned paging, 2026-09-08).
    private var heroPager: some View {
        GeometryReader { geo in
            let pages = heroPages
            let pageWidth = pages.count > 1 ? geo.size.width * 0.62 : geo.size.width
            let spacing: CGFloat = 8
            let index = pages.firstIndex(where: { "\($0.id)" == heroPageID }) ?? 0
            HStack(spacing: spacing) {
                ForEach(pages) { rec in
                    DVRHero(recording: rec, headers: headers,
                            progress: progressFraction(rec), canPlay: actions.canPlay(rec),
                            onPrimary: { heroPrimary(rec) },
                            onSecondary: { heroSecondary(rec) },
                            onStop: { actions.stop(rec) }, canManage: actions.canManage(rec),
                            onInfo: { showInfo(rec) },
                            focusPrefix: "\(rec.id)",
                            menu: { menuItems(for: rec) })
                        .frame(width: pageWidth)
                }
            }
            .offset(x: -CGFloat(index) * (pageWidth + spacing))
            .animation(.smooth(duration: 0.35), value: index)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .overlay(alignment: .leading) {
                if index > 0 {
                    Color.clear
                        .frame(width: 8)
                        .frame(maxHeight: .infinity)
                        .focusable(true)
                        .focused($heroBackCatcherFocused)
                        .onChange(of: heroBackCatcherFocused) { _, focused in
                            guard focused, index > 0 else { return }
                            heroFocus = "\(pages[index - 1].id)|details"
                        }
                }
            }
            .overlay(alignment: .bottom) {
                if pages.count > 1 {
                    HStack(spacing: 8) {
                        ForEach(pages) { rec in
                            Circle()
                                .fill(index == pages.firstIndex(where: { $0.id == rec.id })
                                      ? Color.accentPrimary : Color.textTertiary.opacity(0.5))
                                .frame(width: 10, height: 10)
                        }
                    }
                    .offset(y: 22)
                }
            }
        }
        .frame(height: 420)
    }
    #endif

    private var actions: RecordingActions {
        RecordingActions(servers: servers, modelContext: modelContext, coordinator: coordinator,
                         present: { playingRecording = $0 })
    }

    // MARK: Body

    var body: some View {
        let _ = TabProbe.body("DVRView")
        let _ = refreshDerived()
        NavigationStack {
            ZStack {
                Color.appBackground.ignoresSafeArea()
                if visibleRecordings.isEmpty && savedOnDevice.isEmpty {
                    emptyState
                } else {
                    content
                }
            }
            .overlay(alignment: .bottom) {
                if let playToast {
                    playToastView(playToast)
                        #if os(tvOS)
                        .padding(.bottom, 60)
                        #else
                        .padding(.bottom, 110)
                        #endif
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            #if os(tvOS)
            .toolbar(tvTabBarHidden ? .hidden : .visible, for: .tabBar)
            #else
            // Phone pass (Logan 2026-09-05): no navigation bar; the hero
            // starts under the status bar, sort sits in the library header.
            // iPhone Duo vertical bar: the bar stays on to carry the actions.
            .aerioPhoneNavigationBarHidden()
            #endif
        }
        .confirmationDialog("Sort Recordings", isPresented: $showSortMenu, titleVisibility: .visible) {
            ForEach(SortOrder.allCases, id: \.self) { order in
                Button(order.label) { sortOrderRaw = order.rawValue }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete Recording?", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                if let rec = recordingToDelete { actions.deleteLocal(rec) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteMessage(device: true))
        }
        .alert("Delete from Server?", isPresented: $showDeleteFromServerAlert) {
            Button("Delete", role: .destructive) {
                if let rec = recordingToDelete { actions.deleteFromServer(rec) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteMessage(device: false))
        }
        .alert("Delete from Device?", isPresented: $showDeleteDeviceCopyAlert) {
            Button("Delete", role: .destructive) {
                if let rec = recordingToDelete { actions.deleteDeviceCopy(rec) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The copy saved on this device will be deleted. The recording stays on the Dispatcharr server.")
        }
        .alert("Save to Device?", isPresented: $showDownloadConfirmation) {
            Button("Save") {
                if let rec = recordingToDelete { actions.download(rec) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Download this recording from the Dispatcharr server to your device's local storage.")
        }
        #if os(iOS)
        .programInfoPresenter(item: $infoTarget)
        #else
        .sheet(item: $infoTarget) { ProgramInfoView(target: $0) }
        #endif
        .fullScreenCover(item: $playingRecording) { item in
            PlayerView(
                urls: [item.url],
                title: item.title,
                headers: item.headers,
                isLive: false,
                isDVR: item.isDVR,
                vodID: item.vodID,
                vodServerID: item.serverID,
                vodType: "recording",
                resumePositionMs: item.resumePositionMs
            )
            .onDisappear { refreshProgress() }
        }
        .onChange(of: playerSession.mode) { _, mode in
            // Progress bars refresh after the container player closes.
            if mode == .idle { refreshProgress() }
        }
        // A sync applied resume points from another device (Dispatcharr Sync
        // recProgress, or iCloud): refresh the fractions. progressByID is an
        // input of the derived lists, so they rebuild only when a value changed.
        .onReceive(NotificationCenter.default.publisher(for: .syncManagerDidUpdateWatchProgress)) { _ in
            refreshProgress()
        }
        .task {
            await reconcile()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                if Task.isCancelled { break }
                await reconcile()
            }
        }
        .onAppear {
            refreshProgress()
            art.resolve(visibleRecordings, modelContext: modelContext)
        }
        // Leaving this tab, or entering the fullscreen player, cancels and
        // closes search (Logan 2026-09-16).
        .onDismissSearch {
            #if os(iOS)
            iosSearchFocused = false
            #endif
            #if os(tvOS)
            searchFieldFocused = false
            #endif
            if showSearchField || !searchText.isEmpty { clearSearch() }
        }
        .onChange(of: visibleRecordings.count) { _, _ in
            refreshProgress()
            art.resolve(visibleRecordings, modelContext: modelContext)
        }
    }

    private func deleteMessage(device: Bool) -> String {
        let where_ = device ? "from your device" : "from the Dispatcharr server"
        if let rec = recordingToDelete, !rec.programTitle.isEmpty {
            return "\u{201C}\(rec.programTitle)\u{201D} will be permanently deleted \(where_)."
        }
        return "This recording will be permanently deleted \(where_)."
    }

    private func reconcile() async {
        guard let active = activeServer, active.type == .dispatcharrAPI else { return }
        #if DEBUG
        if DVRFixture.isFixture(active.id.uuidString) { return }
        #endif
        let api = DispatcharrAPI(baseURL: active.effectiveBaseURL,
                                 auth: .apiKey(active.effectiveApiKey),
                                 userAgent: active.effectiveUserAgent,
                                 authMode: active.dispatcharrHeaderMode)
        await coordinator.reconcileDispatcharrRecordings(api: api, serverID: active.id.uuidString,
                                                         modelContext: modelContext)
        art.resolve(visibleRecordings, modelContext: modelContext)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        if isPhone {
            phoneContent
        } else {
            legacyContent
        }
        #else
        legacyContent
        #endif
    }

    #if os(iOS)
    /// Phone: the shared media page, same as Movies and TV Shows (Logan
    /// 2026-09-09); the second deck is Recently Recorded.
    private var phoneContent: some View {
        let library = filteredLibrary
        let cwTitle = continueWatching.allSatisfy(\.isInProgress) ? "Recording Now" : "Continue Watching"
        let recentDeck = recent.count > 1 ? recent : []
        var rows: [PhoneRow] = []
        if !scheduled.isEmpty {
            rows.append(PhoneRow(id: "scheduled") { AnyView(shelf(title: "Scheduled", items: scheduled)) })
        }
        let saved = savedOnDevice
        if !saved.isEmpty {
            rows.append(PhoneRow(id: "saved-on-device") {
                AnyView(shelf(title: PlaylistDeleteCopy.savedOnDeviceSection, items: saved))
            })
        }
        if coordinator.isApproachingQuotaLimit {
            rows.append(PhoneRow(id: "quota") { AnyView(quotaWarning) })
        }
        let kinds = kindsPresent
        return PhoneMediaPage(
            decks: [
                PhoneDeck(title: cwTitle, cards: continueWatching.map { rec in
                    PhoneDeckCard(id: rec.id.uuidString) { AnyView(phoneHero(rec)) }
                }),
                PhoneDeck(title: "Recently Recorded", cards: recentDeck.map { rec in
                    PhoneDeckCard(id: "recent-" + rec.id.uuidString) { AnyView(phoneHero(rec)) }
                }),
            ],
            rows: rows,
            headerTitle: "All Recordings",
            headerCount: library.count,
            sortMenu: {
                AnyView(ForEach(SortOrder.allCases, id: \.self) { order in
                    Button { sortOrderRaw = order.rawValue } label: {
                        if order == sortOrder { Label(order.label, systemImage: "checkmark") } else { Text(order.label) }
                    }
                })
            },
            pills: kinds.count > 1 ? kinds.map(\.label) : [],
            selectedPill: Binding(
                get: { selectedKind?.label },
                set: { label in selectedKind = kinds.first { $0.label == label } }
            ),
            itemCount: library.count,
            cell: { index in AnyView(card(library[index], inGrid: true)) },
            railLetters: railLetters,
            railTarget: { letter in
                library.firstIndex { AlphabetRail.bucket(for: $0.programTitle) == letter }
                    .map(VODWindowList.anchorID)
            },
            // DVR pushes through plain NavigationLinks with no path to read,
            // so this page cannot tell a pushed detail from its root. UIKit
            // pops the detail on the same re-tap either way; the scroll just
            // lands on the list the pop is uncovering.
            owningTab: .dvr
        )
    }

    private func phoneHero(_ rec: Recording) -> some View {
        DVRHero(recording: rec, headers: headers,
                progress: progressFraction(rec), canPlay: actions.canPlay(rec),
                inDeck: true,
                onPrimary: { heroPrimary(rec) },
                onSecondary: { heroSecondary(rec) },
                onStop: { actions.stop(rec) }, canManage: actions.canManage(rec),
                onInfo: { showInfo(rec) },
                menu: { menuItems(for: rec) })
    }
    #endif

    private var legacyContent: some View {
        GeometryReader { outer in
            ZStack(alignment: .topLeading) {
                scrollBody(outer: outer)
                #if os(tvOS)
                // Rail: a sibling of the ScrollView (an overlay was unreachable
                // by the focus engine), shown only while focus is in the grid
                // or on the rail itself, sliding in from the left edge like
                // Movies and TV Shows (Logan 2026-09-05).
                if filteredLibrary.count > railMinimumCount, let railTop, railVisible {
                    ZStack(alignment: .topLeading) {
                        Color.clear
                            .frame(width: railWidth,
                                   height: max(0, outer.size.height + outer.safeAreaInsets.top - railTop))
                            .focusable(true)
                            .focused($railCatcherFocused)
                            .onChange(of: railCatcherFocused) { _, focused in
                                if focused { railFocusRequest = "#" }
                            }
                            .padding(.top, railTop)
                        AlphabetRail(
                            available: railLetters,
                            focusRequest: Binding(get: { railFocusRequest }, set: { railFocusRequest = $0 }),
                            onFocusChange: { focused in
                                railFocused = focused
                                updateRailVisibility()
                            },
                            onExitRight: {
                                let items = filteredLibrary
                                if let last = scrollNumbers.lastGridFocus, items.contains(where: { $0.id == last }) {
                                    gridFocus = last
                                } else if let first = items.first?.id {
                                    gridFocus = first
                                } else {
                                    heroFocus = primaryFocusID
                                }
                            },
                            onExitUp: { heroFocus = primaryFocusID }
                        ) { letter in
                            jumpToLetter(letter)
                        }
                        .frame(width: railWidth)
                        .padding(.top, railTop)
                    }
                    // Centred between the display edge and the first card
                    // column; follows the safe area on any display.
                    .padding(.leading, max(0, (outer.safeAreaInsets.leading + sectionInset - railWidth) / 2))
                    .ignoresSafeArea(.container, edges: [.top, .leading])
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
                #else
                // Phone: same rail as Movies, parked at the right edge and
                // centered on the visible grid (Logan 2026-09-05).
                // Three columns: nine posters fill the display, so the rail
                // is worth having from nine (Logan 2026-09-05); tvOS keeps 15.
                // Stays mounted and fades with a local animation (a sibling
                // mount with a transition caught the scroll; same as Movies).
                if isPhone, filteredLibrary.count >= phoneRailMinimumCount {
                    DVRPhoneRail(state: scrollNumbers.phoneRail, letters: railLetters, railWidth: railWidth,
                                 boxWidth: outer.size.width, boxHeight: outer.size.height + outer.safeAreaInsets.top) { letter in
                        jumpToLetter(letter)
                    }
                }
                #endif
            }
            .onPreferenceChange(GridTopKey.self) { gridTopY in
                guard let gridTopY else { return }
                scrollNumbers.gridTopVisible = gridTopY
                #if os(tvOS)
                let centered = max(8, (outer.size.height + outer.safeAreaInsets.top - AlphabetRail.totalHeight) / 2 + 80)
                let top = max(centered, gridTopY + 24)
                // Only the visible rail tracks the scroll; a hidden rail's
                // position waits in the holder until it shows (#127).
                scrollNumbers.pendingRailTop = top
                if railVisible, railTop != top { railTop = top }
                #else
                // Same rules as Movies: the flip runs in no animation
                // transaction (the rail animates itself), and the park
                // position moves in 4pt steps only while the rail shows.
                let want = gridTopY <= 110
                // The park position is set ONCE, at the moment the rail
                // appears, and never tracks the scroll. Writes go to the rail's
                // own observable so only the rail overlay re-renders.
                let rail = scrollNumbers.phoneRail
                if want != rail.visible {
                    if want { rail.top = (max(0, gridTopY) / 8).rounded() * 4 }
                    rail.visible = want
                }
                #endif
            }
            #if os(tvOS)
            .onChange(of: gridFocus) { _, id in
                if let id { scrollNumbers.lastGridFocus = id }
                updateRailVisibility()
            }
            #endif
        }
    }

    private struct GridTopKey: PreferenceKey {
        nonisolated(unsafe) static var defaultValue: CGFloat? = nil
        static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
            if let v = nextValue() { value = v }
        }
    }

    private var railLetters: Set<String> { derived.railLetters }

    private func jumpToLetter(_ letter: String) {
        let items = filteredLibrary
        guard let index = items.firstIndex(where: { AlphabetRail.bucket(for: $0.programTitle) == letter }) else { return }
        let id = items[index].id
        debugLog("[RAIL] dvr jump \(letter) index=\(index) pitch=\(rowPitch) gridTop=\(gridTopVisible) scrollY=\(lastScrollY)")
        if rowPitch > 0 {
            // Absolute offset: scrollTo(id) silently no-ops for lazy grid
            // rows not yet built.
            let row = index / gridColumns
            let gridTopContent = gridTopVisible + lastScrollY
            #if os(tvOS)
            let gridLead: CGFloat = 20   // the grid's vertical padding
            #else
            let gridLead: CGFloat = 0
            #endif
            let y = gridTopContent + gridLead + CGFloat(row) * rowPitch - 24
            withAnimation(.easeInOut(duration: 0.25)) { scrollPosition.scrollTo(y: max(0, y)) }
        }
        #if os(tvOS)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { gridFocus = id }
        #endif
    }

    #if os(tvOS)
    private func updateRailVisibility() {
        let want = gridFocus != nil || railFocused
        railHideTask?.cancel()
        if want {
            if !railVisible {
                if let top = scrollNumbers.pendingRailTop, railTop != top { railTop = top }
                withAnimation(.easeOut(duration: 0.3)) { railVisible = true }
            }
        } else if railVisible {
            railHideTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, gridFocus == nil, !railFocused else { return }
                withAnimation(.easeIn(duration: 0.2)) { railVisible = false }
            }
        }
    }
    #endif

    private func scrollBody(outer: GeometryProxy) -> some View {
        ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: false) {
            // Plain stack: a LazyVStack unloaded the Recording Now shelf once
            // it scrolled off, so Up from Recent landed on a UIKit filler and
            // nudged the scroll before the shelf came back (trace 2026-09-05
            // 01:47:12). The grid below stays lazy.
            VStack(alignment: .leading, spacing: sectionSpacing) {
                #if os(iOS)
                if isPhone, !continueWatching.isEmpty {
                    // Phone (Logan 2026-09-05): a deck of every recording that
                    // is started but unfinished, a recording in progress first.
                    Text(continueWatching.allSatisfy(\.isInProgress) ? "Recording Now" : "Continue Watching")
                        .scaledFont(.headlineSmall)
                        .foregroundColor(.textPrimary)
                        .padding(.horizontal, sectionInset)
                    PhoneCardDeck(items: continueWatching, cardHeight: 220) { rec in
                        DVRHero(recording: rec, headers: headers,
                                progress: progressFraction(rec), canPlay: actions.canPlay(rec),
                                inDeck: true,
                                onPrimary: { heroPrimary(rec) },
                                onSecondary: { heroSecondary(rec) },
                                onStop: { actions.stop(rec) }, canManage: actions.canManage(rec),
                                onInfo: { showInfo(rec) },
                                menu: { menuItems(for: rec) })
                    }
                } else if let hero = heroRecording {
                    DVRHero(recording: hero, headers: headers,
                            progress: progressFraction(hero), canPlay: actions.canPlay(hero),
                            onPrimary: { heroPrimary(hero) },
                            onSecondary: { heroSecondary(hero) },
                            onStop: { actions.stop(hero) }, canManage: actions.canManage(hero),
                            onInfo: { showInfo(hero) },
                            menu: { menuItems(for: hero) })
                }
                #else
                if let hero = heroRecording {
                    // Section header above the hero (Logan 2026-09-11), styled
                    // and inset exactly like the shelf titles below, with a
                    // shelf's title-to-cards gap under it. Not focusable.
                    VStack(alignment: .leading, spacing: 8) {
                    if heroIsContinueWatching {
                        Text(continueWatchingTitle)
                            .scaledFont(.headlineSmall)
                            .foregroundColor(.textPrimary)
                            .padding(.horizontal, sectionInset)
                    }
                    #if os(tvOS)
                    // Down from the tab bar lands on whatever is geometrically
                    // below the DVR pill (trace 2026-09-05 01:31: the second
                    // Recent card). While no hero button has focus, a
                    // full-width catcher above the hero takes that hop and
                    // forwards it to the primary button, same as Movies.
                    if heroFocus == nil {
                        Color.clear
                            .frame(height: 8)
                            .frame(maxWidth: .infinity)
                            .focusable(true)
                            .focused($catcherFocused)
                            .onChange(of: catcherFocused) { _, focused in
                                guard focused else { return }
                                heroFocus = primaryFocusID
                            }
                    } else {
                        Color.clear.frame(height: 8)
                    }
                    #endif
                    #if os(tvOS)
                    heroPager
                        .focusedDVRHero($heroFocus)
                        .id("hero")
                    #else
                    DVRHero(recording: hero, headers: headers,
                            progress: progressFraction(hero), canPlay: actions.canPlay(hero),
                            onPrimary: { heroPrimary(hero) },
                            onSecondary: { heroSecondary(hero) },
                            onStop: { actions.stop(hero) }, canManage: actions.canManage(hero),
                            onInfo: { showInfo(hero) },
                            menu: { menuItems(for: hero) })
                    #endif
                    }
                }
                #endif
                if !recordingNow.isEmpty {
                    shelf(title: "Recording Now", items: recordingNow)
                }
                if !scheduled.isEmpty {
                    shelf(title: "Scheduled", items: scheduled)
                }
                if !savedOnDevice.isEmpty {
                    shelf(title: PlaylistDeleteCopy.savedOnDeviceSection, items: savedOnDevice)
                }
                if recent.count > 1 {
                    #if os(iOS)
                    if isPhone {
                        // Phone (Logan 2026-09-05): the same deck as Continue Watching.
                        Text("Recent Recordings")
                            .scaledFont(.headlineSmall)
                            .foregroundColor(.textPrimary)
                            .padding(.horizontal, sectionInset)
                        PhoneCardDeck(items: recent, cardHeight: 220) { rec in
                            DVRHero(recording: rec, headers: headers,
                                    progress: progressFraction(rec), canPlay: actions.canPlay(rec),
                                    inDeck: true,
                                    onPrimary: { heroPrimary(rec) },
                                    onSecondary: { heroSecondary(rec) },
                                    onStop: { actions.stop(rec) }, canManage: actions.canManage(rec),
                                    onInfo: { showInfo(rec) },
                                    menu: { menuItems(for: rec) })
                        }
                    } else {
                        shelf(title: "Recent Recordings", items: recent)
                    }
                    #else
                    shelf(title: "Recent Recordings", items: recent)
                    #endif
                }
                if coordinator.isApproachingQuotaLimit {
                    quotaWarning
                }
                if !library.isEmpty {
                    libraryHeader(proxy: proxy)
                        .id("dvr-library")
                    grid
                }
            }
            #if os(iOS)
            .padding(.bottom, PadTabPill.isActive ? PadTabPill.clearanceUnderSafeArea : 80)
            #else
            .padding(.bottom, 80)
            #endif
            #if os(tvOS)
            // Clear the floating tab bar (the scroll ignores the top inset
            // so the hero art can run full bleed, like Movies).
            .padding(.top, 190)
            #endif
        }
        .coordinateSpace(name: "dvrScroll")
        #if os(iOS)
        // Content flows under the tab bar like Movies and Live TV: without
        // these the system bar painted a solid platter over a hard edge
        // (Logan 2026-09-09).
        .ignoresSafeArea(.container, edges: .bottom)
        .aerioContentUnderTabBar()
        .aerioNoTopScrollEdge()
        #endif
        .scrollPosition($scrollPosition)
        #if os(iOS)
        // iPad: re-tapping the DVR tab while on it brings the page back to the
        // top (phone does the same inside PhoneMediaPage).
        .onReceive(
            NotificationCenter.default.publisher(for: .aerioTabReselected)
        ) { note in
            guard (note.userInfo?["tab"] as? String) == AppTab.dvr.rawValue else { return }
            withAnimation(.easeInOut(duration: 0.3)) { scrollPosition.scrollTo(edge: .top) }
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
            // Same tracker as Movies and Live TV (hide after 48 pt down, show
            // after 12 pt up); the flag is read, not observed, so no DVR
            // re-render per frame.
            if let flip = tabBarTracker.update(oldY: scrollNumbers.lastScrollY, newY: y,
                                               hidden: TabBarCollapseState.shared.collapsed) {
                TabBarCollapseState.shared.set(flip)
            }
            scrollNumbers.lastScrollY = y
        }
        #endif
        #if os(tvOS)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
            scrollNumbers.lastScrollY = y
            // Same rule as Movies: hide the bar once the hero has scrolled
            // away and the scroll has settled; show it at once on the way up.
            let hide = y > heroHideThreshold
            wantsTabBarHidden = hide
            let wantHidden = hide || tvTabBarHidden
            if TVTabBarScrollState.shared.isHidden != wantHidden {
                TVTabBarScrollState.shared.isHidden = wantHidden
            }
            if !hide, tvTabBarHidden {
                tvTabBarHidden = false
            } else if hide, !tvTabBarHidden, scrollIsIdle {
                tvTabBarHidden = true
            }
        }
        .onScrollPhaseChange { _, phase in
            scrollIsIdle = phase == .idle
            if phase == .idle, wantsTabBarHidden, !tvTabBarHidden { tvTabBarHidden = true }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: .aerioTabScrollToTop)) { notif in
            guard (notif.userInfo?["tab"] as? String) == AppTab.dvr.rawValue else { return }
            withAnimation(.easeInOut(duration: 0.3)) { scrollPosition.scrollTo(edge: .top) }
            tvTabBarHidden = false
            wantsTabBarHidden = false
            if TVTabBarScrollState.shared.isHidden { TVTabBarScrollState.shared.isHidden = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { heroFocus = primaryFocusID }
        }
        .onChange(of: heroFocus) { _, id in
            if let id, let rec = heroPages.first(where: { id.hasPrefix("\($0.id)|") }),
               "\(rec.id)" != heroPageID {
                debugLog("[HERO] dvr page \(heroPageLabel(heroPageID)) -> \(heroPageLabel("\(rec.id)")) (focus \(id))")
                withAnimation(.smooth(duration: 0.35)) { heroPageID = "\(rec.id)" }
            }
            // A hero button gaining focus while the page is scrolled brings
            // the page back to the top so the (system-collapsed) bar expands
            // fully, focus staying on the button (Logan 2026-09-05: the bar
            // stayed half hidden with the hero focused). Same rule as Movies.
            guard id != nil, !TVFocusBridge.isTabBarOnScreen(preferredTitle: AppTab.dvr.title) else { return }
            withAnimation(.smooth(duration: 0.45)) { scrollPosition.scrollTo(edge: .top) }
            tvTabBarHidden = false
            wantsTabBarHidden = false
            if TVTabBarScrollState.shared.isHidden { TVTabBarScrollState.shared.isHidden = false }
        }
        #endif
        }   // ScrollViewReader
    }

    /// Same warning My Recordings shows on iOS: local storage near its cap.
    private var quotaWarning: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
            Text("Storage is approaching the limit. New recordings may not finish.")
                .scaledFont(.labelMedium)
                .foregroundColor(.textPrimary)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.yellow.opacity(0.15)))
        .padding(.horizontal, sectionInset)
    }

    /// The Continue Watching header (24 pt semibold) plus the 8 pt shelf gap
    /// under it pushes the hero down by 37 pt (Logan 2026-09-11).
    private var heroHideThreshold: CGFloat {
        (heroRecording != nil ? 620 : 260) + (heroIsContinueWatching ? 37 : 0)
    }

    private var sectionSpacing: CGFloat {
        #if os(tvOS)
        return 28
        #else
        return 20
        #endif
    }

    private func heroPrimary(_ rec: Recording) {
        if rec.isInProgress {
            // Watch from Start while the recording continues.
            if rec.destination == .dispatcharrServer { actions.playServer(rec, fromStart: true) }
        } else {
            actions.play(rec)
        }
    }

    private func heroSecondary(_ rec: Recording) {
        if rec.isInProgress {
            if rec.destination == .dispatcharrServer { actions.playServer(rec, liveEdge: true) }
        } else if rec.destination == .local, let path = rec.resolvedLocalFilePath {
            // Play from Beginning: local files ignore the saved position.
            if let id = rec.watchProgressID {
                WatchProgressManager.delete(vodID: id, serverID: rec.serverID)
            }
            actions.playLocal(rec, path: path)
        } else {
            actions.playServer(rec, fromStart: true)
        }
    }

    // MARK: Shelves

    private func shelf(title: String, items: [Recording]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .scaledFont(.headlineSmall)
                .foregroundColor(.textPrimary)
                .padding(.horizontal, sectionInset)
            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy (#127): the Scheduled row alone can hold 100+ cards,
                // and a plain HStack built every one on each body pass.
                LazyHStack(alignment: .top, spacing: gridSpacing) {
                    ForEach(items, id: \.id) { rec in
                        card(rec)
                            .frame(width: shelfCardWidth)
                    }
                }
                .padding(.horizontal, sectionInset)
                #if os(tvOS)
                .padding(.vertical, 20)
                #endif
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private var sectionInset: CGFloat {
        #if os(tvOS)
        return 60
        #else
        return 16
        #endif
    }

    private var shelfCardWidth: CGFloat {
        #if os(tvOS)
        return 340
        #else
        return isPhone ? 150 : 220
        #endif
    }

    private var isPhone: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    // MARK: Library header + grid

    private func libraryHeader(proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                // Plain text, tappable on the phone: scrolls the library to
                // the top of the page (Logan 2026-09-05), same as Movies.
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(isSearching ? "Results" : "All Recordings")
                        .scaledFont(.headlineSmall)
                        .foregroundColor(.textPrimary)
                    Text("\(filteredLibrary.count)")
                        .scaledFont(.labelMedium.subtext())
                        .foregroundColor(Color.contrastText(.textTertiary))
                }
                .contentShape(Rectangle())
                #if os(iOS)
                .onTapGesture {
                    guard isPhone else { return }
                    withAnimation(.easeInOut(duration: 0.55)) { proxy.scrollTo("dvr-library", anchor: .top) }
                }
                #endif
                #if os(tvOS)
                tvHeaderControls
                    .padding(.leading, 12)
                Spacer()
                #else
                Spacer()
                iOSHeaderControls
                #endif
            }
            .padding(.horizontal, sectionInset)
            #if os(tvOS)
            .focusSection()
            #endif
            #if os(iOS)
            if showSearchField {
                iOSSearchField
                    .padding(.horizontal, sectionInset)
            }
            #endif

            if kindsPresent.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        kindPill("All", isSelected: selectedKind == nil) { selectedKind = nil }
                        ForEach(kindsPresent) { k in
                            kindPill(k.label, isSelected: selectedKind == k) {
                                selectedKind = (selectedKind == k) ? nil : k
                            }
                        }
                    }
                    .padding(.horizontal, sectionInset)
                    #if os(tvOS)
                    .padding(.vertical, 12)
                    #endif
                }
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    #if os(tvOS)
    /// Search field (when open), then the Search, Sort and Filter circles:
    /// the same row Movies and TV Shows carry (Logan 2026-09-10).
    private var tvHeaderControls: some View {
        HStack(spacing: 14) {
            if showSearchField {
                DarkFocusTextFieldRepresentable(
                    text: $searchText,
                    placeholder: "Search recordings",
                    isSecure: false,
                    fontSize: 24,
                    verticalInset: 6,
                    onFocusChange: { searchFieldFocused = $0 }
                )
                .frame(width: 380, height: 60)
                .clipShape(Capsule())
                .background(Capsule().fill(Color.elevatedBackground))
                .overlay(
                    Capsule()
                        .stroke(Color.accentPrimary, lineWidth: searchFieldFocused ? 3 : 0)
                        .animation(.easeInOut(duration: 0.15), value: searchFieldFocused)
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            TVNavActionCircle(systemImage: "magnifyingglass", label: "Search", isSelected: showSearchField) {
                withAnimation(.spring(response: 0.25)) {
                    showSearchField.toggle()
                    if !showSearchField { searchText = "" }
                }
            }
            if isSearching {
                TVNavActionCircle(systemImage: "xmark", label: "Clear Search") { clearSearch() }
            }
            TVNavActionCircle(systemImage: "arrow.up.arrow.down", label: "Sort") { showSortMenu = true }
            TVNavActionCircle(systemImage: "line.3.horizontal.decrease", label: "Filter",
                              isSelected: !hiddenChannels.isEmpty) {
                showFilterMenu = true
            }
        }
        .fullScreenCover(isPresented: $showFilterMenu) {
            MoviesFilterPage(
                providerNames: [:],
                disabledProviders: .constant([]),
                groups: channelNames,
                hiddenGroups: $hiddenChannels,
                onChange: { HiddenGroupsStore.save(hiddenChannels, forKey: "hiddenDvrChannels") }
            )
            .presentationBackground(.clear)
        }
    }
    #endif

    #if os(iOS)
    private var iOSHeaderControls: some View {
        HStack(spacing: 8) {
            Button {
                if showSearchField {
                    withAnimation(.spring(response: 0.3)) { clearSearch() }
                } else {
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { showSearchField = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { iosSearchFocused = true }
                }
            } label: { iOSCircle("magnifyingglass") }
                .accessibilityLabel(showSearchField ? "Close search" : "Search")
            Menu {
                ForEach(SortOrder.allCases, id: \.self) { order in
                    Button {
                        sortOrderRaw = order.rawValue
                    } label: {
                        if order == sortOrder {
                            Label(order.label, systemImage: "checkmark")
                        } else {
                            Text(order.label)
                        }
                    }
                }
            } label: { iOSCircle("arrow.up.arrow.down") }
            .accessibilityLabel("Sort")
            Button { showManageChannels = true } label: { iOSCircle("line.3.horizontal.decrease") }
                .accessibilityLabel("Filter")
        }
        .sheet(isPresented: $showManageChannels) {
            ManageGroupsSheet(
                title: "Manage Channels",
                allGroups: channelNames,
                storageKey: "hiddenDvrChannels",
                onDismiss: { updated in hiddenChannels = updated }
            )
        }
    }

    private var iOSSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .scaledFont(.system(size: 15, weight: .semibold))
                .foregroundColor(Color.contrastText(.textSecondary))
            TextField("Search recordings", text: $searchText)
                .scaledFont(.system(size: 16))
                .foregroundColor(.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($iosSearchFocused)
            Button {
                iosSearchFocused = false
                withAnimation(.spring(response: 0.25)) { clearSearch() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.system(size: 16))
                    .foregroundColor(Color.contrastText(.textSecondary))
            }
            .accessibilityLabel("Clear and close search")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .background(Capsule().fill(Color.elevatedBackground))
    }

    private func iOSCircle(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
            .foregroundColor(.textPrimary)
            .frame(width: 38, height: 38)
            .background(Circle().fill(Color.textPrimary.opacity(0.08)))
    }
    #endif

    @ViewBuilder
    private func kindPill(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        Button(action: action) {
            Text(title).scaledFont(.system(size: 22, weight: .semibold))
        }
        .buttonStyle(MoviesPillStyle(isSelected: isSelected))
        #else
        Button(action: action) {
            Text(title)
                .scaledFont(.labelMedium)
                .foregroundColor(isSelected ? .appBackground : Color.contrastText(.textSecondary))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(isSelected ? Color.accentPrimary : Color.elevatedBackground))
        }
        .buttonStyle(.plain)
        #endif
    }

    private var grid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: gridSpacing), count: gridColumns)
        let items = filteredLibrary
        let firstID = items.first?.id
        return LazyVGrid(columns: columns, alignment: .leading, spacing: gridRowSpacing) {
            ForEach(items, id: \.id) { rec in
                card(rec, inGrid: true)
                    .background(GeometryReader { g in
                        Color.clear.onAppear {
                            if rec.id == firstID { scrollNumbers.rowPitch = g.size.height + gridRowSpacing }
                        }
                    })
            }
        }
        .background(GeometryReader { g in
            Color.clear.preference(key: GridTopKey.self,
                                   value: g.frame(in: .named("dvrScroll")).minY.rounded())
        })
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { w in
            if !isPhone && w != gridWidth { gridWidth = w }
        }
        #endif
        // Phone: 2 pt extra each side (column gap 8) so the alphabet rail
        // at the edge clears the posters (Logan 2026-09-09).
        .padding(.horizontal, isPhone ? 2 : 0)
        .padding(.horizontal, sectionInset)
        #if os(tvOS)
        .padding(.vertical, 20)
        // Last row's title and metadata must clear the bottom edge.
        .padding(.bottom, tvPosterGridBottomInset)
        .focusSection()
        #endif
    }

    private var gridRowSpacing: CGFloat {
        #if os(tvOS)
        return 44
        #else
        return 16
        #endif
    }

    // MARK: Cards

    @ViewBuilder
    private func card(_ rec: Recording, inGrid: Bool = false) -> some View {
        let button = Button {
            select(rec)
        } label: {
            #if os(iOS)
            if isPhone || inGrid {
                // iPad grid: the same 2:3 poster as the phone and Android tablet.
                DVRPosterCard(recording: rec, headers: headers, progress: progressFraction(rec))
            } else {
                DVRRecordingCard(recording: rec, headers: headers, progress: progressFraction(rec))
            }
            #else
            DVRRecordingCard(recording: rec, headers: headers, progress: progressFraction(rec))
            #endif
        }
        #if os(tvOS)
        .buttonStyle(MoviesPosterFocusStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu { menuItems(for: rec) }
        .id(rec.id)
        #if os(tvOS)
        if inGrid {
            button.focused($gridFocus, equals: rec.id)
        } else {
            button
        }
        #else
        button
        #endif
    }

    /// The Live TV program info sheet for a recording. The guide row that
    /// matches by title and air window lends its description, category and
    /// Dispatcharr program id (the sheet lazy-loads art and categories from
    /// it); the recording's own fields cover the rest.
    private func showInfo(_ rec: Recording) {
        #if os(iOS)
        debugLog("[DECK] card tap (DVR) \(Int((CACurrentMediaTime() - PhoneCardDeckStats.lastDragEnded) * 1000)) ms after last drag end")
        #endif
        let title = rec.programTitle
        let sid = rec.serverID
        let start = rec.scheduledStart
        let end = rec.scheduledEnd
        var descriptor = FetchDescriptor<EPGProgram>(
            predicate: #Predicate<EPGProgram> { p in
                p.serverID == sid && p.title == title && p.startTime < end && p.endTime > start
            }
        )
        descriptor.fetchLimit = 1
        let epg = try? modelContext.fetch(descriptor).first
        let shownTitle = title.isEmpty ? "Recording" : title
        // The recording's own saved channel first, then the playlist's
        // channel by id. None saved (an adopted file) or a saved name that
        // only repeats the title is no channel: Program Info then leaves its
        // Channel row and the line above the title out (Android c24e45aa).
        let channelName = RecordingChannelName.shown(saved: rec.channelName, title: shownTitle)
            ?? (ChannelStore.shared.channels.first(where: {
                $0.id == rec.channelID || $0.dispatcharrChannelID.map(String.init) == rec.channelID
            })?.name ?? "")
        infoTarget = ProgramInfoTarget(
            channelName: channelName,
            title: shownTitle,
            start: epg?.startTime ?? start,
            end: epg?.endTime ?? end,
            description: rec.programDescription.isEmpty ? (epg?.programDescription ?? "") : rec.programDescription,
            category: (rec.epgCategory ?? "").isEmpty ? (epg?.category ?? "") : (rec.epgCategory ?? ""),
            programID: rec.dispatcharrProgramID ?? epg?.programID,
            subTitle: rec.subTitle ?? epg?.subTitle,
            season: rec.seasonNumber ?? epg?.season,
            episode: rec.episodeNumber ?? epg?.episode,
            isNew: epg?.isNew ?? false,
            isLiveBroadcast: epg?.isLiveBroadcast ?? false,
            isPremiere: epg?.isPremiere ?? false,
            isFinale: epg?.isFinale ?? false,
            isRepeat: epg?.isRepeat ?? false,
            recording: recordingFacts(rec))
    }

    private func recordingFacts(_ rec: Recording) -> RecordingFacts {
        let path = rec.dispatcharrFileURL ?? rec.resolvedLocalFilePath ?? ""
        var ext = URL(string: path).map { $0.pathExtension } ?? (path as NSString).pathExtension
        if ext.isEmpty, let name = rec.remoteFileName ?? rec.resolvedLocalFilePath {
            ext = (name as NSString).pathExtension
        }
        let location: String
        if rec.destination == .local {
            location = "This Device"
        } else {
            location = servers.first(where: { $0.id.uuidString == rec.serverID })?.name ?? "Dispatcharr"
        }
        let status: String
        switch rec.status {
        case .scheduled: status = "Scheduled"
        case .recording: status = "Recording"
        case .completed: status = "Completed"
        case .failed:
            // The reason a recording failed rides its status ("Failed: No
            // data was written"), as on Android.
            let reason = rec.failureReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            status = reason.isEmpty ? "Failed" : "Failed: \(reason)"
        default: status = rec.statusRaw.capitalized
        }
        return RecordingFacts(recordedOn: rec.shownStart,
                              windowStart: rec.shownStart, windowEnd: rec.shownEnd,
                              fileSizeBytes: rec.fileSizeBytes,
                              format: ext.lowercased() == "m3u8" ? "HLS" : ext,
                              location: location, status: status,
                              videoCodec: rec.videoCodec, resolution: rec.videoResolution,
                              frameRate: rec.videoFrameRate, videoBitrateKbps: rec.videoBitrateKbps,
                              audioCodec: rec.audioCodec, audioChannels: rec.audioChannels)
    }

    private func select(_ rec: Recording) {
        if actions.canPlay(rec) {
            actions.play(rec)
        } else if rec.isUpcoming {
            // Scheduled: nothing to play; the menu carries Cancel.
            debugLog("[DVR] select scheduled \(rec.programTitle): use the context menu to cancel")
        } else {
            // Nothing to play (an on-device capture that failed or is still
            // writing, or a file that is gone): say so, in Android's words
            // (DvrMediaTabContent.play), instead of doing nothing.
            debugLog("[DVR] select \(rec.statusRaw) \(rec.destination == .local ? "on-device" : "server") recording: nothing to play"
                     + (rec.isLocalFileMissing ? " (file missing)" : ""))
            showPlayToast(rec.isInProgress ? "This recording is not playable yet."
                                           : "This recording has no playable file yet.")
        }
    }

    private func showPlayToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) { playToast = message }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if playToast == message {
                withAnimation(.easeInOut(duration: 0.2)) { playToast = nil }
            }
        }
    }

    /// The app's toast capsule (the Guide's staging toast and the Multiview
    /// picker's use the same look).
    private func playToastView(_ text: String) -> some View {
        Text(text)
            #if os(tvOS)
            .scaledFont(.system(size: 22, weight: .semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            #else
            .scaledFont(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            #endif
            .multilineTextAlignment(.center)
            .foregroundColor(.white)
            .background(Capsule().fill(Color.black.opacity(0.85)))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
            .padding(.horizontal, 16)
            .accessibilityLabel(text)
    }

    // MARK: Menu

    @ViewBuilder
    private func menuItems(for rec: Recording) -> some View {
        Button { showInfo(rec) } label: { Label("Program Info", systemImage: "info.circle") }
        if rec.isCompleted || rec.status == .stopped || rec.status == .interrupted {
            // Same wording as the hero card's primary button: "Resume" when
            // the recording has saved progress (GH #93 follow-up, Logan
            // 2026-10-12: the long-press menu had no Resume). Not for a file
            // that is gone (shown as missing; Delete from Device stays).
            if !rec.isLocalFileMissing {
                Button { actions.play(rec) } label: {
                    Label(progressFraction(rec) > 0 ? "Resume" : "Play", systemImage: "play.fill")
                }
            }
            if rec.destination == .dispatcharrServer, rec.remoteRecordingID != nil {
                Button { actions.playServer(rec, fromStart: true) } label: {
                    Label("Watch from Beginning", systemImage: "backward.end.fill")
                }
                Button { recordingToDelete = rec; showDownloadConfirmation = true } label: {
                    Label("Save to Device", systemImage: "square.and.arrow.down")
                }
                if actions.canManage(rec) {
                    Button { actions.runComskip(rec) } label: {
                        Label("Remove Commercials", systemImage: "scissors")
                    }
                }
            }
        }
        if rec.isInProgress {
            if rec.destination == .dispatcharrServer, rec.dispatcharrFileURL != nil {
                if progressFraction(rec) > 0 {
                    Button { actions.playServer(rec) } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                }
                Button { actions.playServer(rec, liveEdge: true) } label: {
                    Label("Start at Live", systemImage: "play.fill")
                }
                Button { actions.playServer(rec, fromStart: true) } label: {
                    Label("Watch from Beginning", systemImage: "backward.end.fill")
                }
            }
            if actions.canManage(rec) {
                Button { actions.stop(rec) } label: { Label("Stop Recording", systemImage: "stop.fill") }
            }
        }
        if rec.isUpcoming, actions.canManage(rec) {
            Button(role: .destructive) { actions.cancel(rec) } label: {
                Label("Cancel Recording", systemImage: "xmark.circle")
            }
        }
        if !rec.isUpcoming {
            if rec.destination == .local {
                Button(role: .destructive) { recordingToDelete = rec; showDeleteConfirmation = true } label: {
                    Label("Delete from Device", systemImage: "trash")
                }
            } else {
                // A server recording saved with "Save to Device" also has
                // bytes on this device: offer BOTH, and never gate the
                // device copy on DVR access (it is the user's own file).
                if actions.hasDeviceCopy(rec) {
                    Button(role: .destructive) { recordingToDelete = rec; showDeleteDeviceCopyAlert = true } label: {
                        Label("Delete from Device", systemImage: "trash")
                    }
                }
                if actions.canManage(rec) {
                    Button(role: .destructive) { recordingToDelete = rec; showDeleteFromServerAlert = true } label: {
                        Label("Delete from Server", systemImage: "trash")
                    }
                }
            }
        }
    }

    // MARK: Empty

    private var emptyStateHint: String {
        if ChannelStore.shared.activeServer?.dispatcharrCanManageDVR == false {
            return "Your account can't schedule recordings. Ask your server administrator for DVR access."
        }
        #if os(tvOS)
        return "To record, hold Select on a show in the guide or on a channel and choose Record, or use the Record button in the player."
        #else
        return "To record, press and hold a show in the guide or a channel and choose Record, or tap Record in the player."
        #endif
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "record.circle")
                .scaledFont(.system(size: 56))
                .foregroundColor(Color.contrastText(.textTertiary))
            Text("No Recordings")
                .scaledFont(.headlineLarge)
                .foregroundColor(.textPrimary)
            Text(emptyStateHint)
                .scaledFont(.bodySmall.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
        }
        .padding()
    }
}

// MARK: - Hero

/// Full-bleed hero, same construction as MoviesHero (art clipped to the
/// rounded shape, alpha-mask fades, copy over it, capsule actions).
struct DVRHero<Menu: View>: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    /// Settings > Appearance > Text Size: the hero keeps its fixed height
    /// (focus and scroll thresholds depend on it), so copy sheds lines instead.
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.aerioSubtextScale) private var subtextScale
    let recording: Recording
    var headers: [String: String] = [:]
    let progress: Double
    let canPlay: Bool
    /// Inside the phone card deck: the deck owns the margins.
    var inDeck: Bool = false
    let onPrimary: () -> Void
    let onSecondary: () -> Void
    let onStop: () -> Void
    /// Dispatcharr 0.30 DVR access: a "view" account never sees Stop
    /// Recording on the hero (the row menu hides it the same way).
    var canManage: Bool = true
    /// Phone: a tap on the card itself (outside its buttons) opens the
    /// program info sheet (Logan 2026-09-05).
    var onInfo: (() -> Void)? = nil
    /// tvOS pager: focus ids become "<prefix>|<role>" so each page's
    /// buttons are distinct (Movies uses "<page id>|primary" the same way).
    var focusPrefix: String? = nil
    @ViewBuilder let menu: () -> Menu
    /// The row menu behind the right-most options circle (Logan 2026-09-10, all platforms).
    @State private var showOptions = false

    #if os(tvOS)
    @Environment(\.dvrHeroFocusBinding) private var focusBinding
    private let heroHeight: CGFloat = 420
    private let corner: CGFloat = 24
    private let copyInset: CGFloat = 44
    private let metaSize: CGFloat = 20
    private var titleFont: AerioFont { .displayLarge }
    #else
    private let heroHeight: CGFloat = 220
    private let corner: CGFloat = 16
    private let copyInset: CGFloat = 16
    private let metaSize: CGFloat = 13
    private var titleFont: AerioFont { .displayMedium }
    #endif

    private var artworkURL: URL? { (recording.backdropURL ?? recording.posterURL).flatMap { URL(string: $0) } }
    private var logoURL: URL? { recording.channelLogoURL.flatMap { URL(string: $0) } }

    var body: some View {
        #if os(tvOS)
        ZStack(alignment: .leading) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .mask(leadingFadeMask)
                .mask(bottomFadeMask)
            copy
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, inDeck ? 0 : 16)
        #else
        ZStack(alignment: .leading) {
            artwork
            LinearGradient(
                stops: [
                    .init(color: Color.appBackground.opacity(0.05), location: 0),
                    .init(color: Color.appBackground.opacity(0.92), location: 1)
                ],
                startPoint: .top, endPoint: .bottom)
            copy
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .onTapGesture { onInfo?() }
        // In the deck the deck places the card at the grid's edge; only the
        // standalone hero keeps its own 16 pt (was unconditional on iOS,
        // which is why the DVR deck sat 16 pt in, Logan 2026-09-09).
        .padding(.horizontal, inDeck ? 0 : 16)
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        GeometryReader { geo in
            if let url = artworkURL {
                // Opaque placeholder: a clear one let the page show through
                // the card while its art loaded (Logan 2026-09-09).
                AuthPosterImage(url: url, headers: headers, placeholder: .cardBackground, maxPixel: 1920)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            } else {
                ZStack {
                    Color.cardBackground
                    if let logoURL {
                        AuthPosterImage(url: logoURL, headers: headers, placeholder: .clear, maxPixel: 600)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width * 0.28)
                            .opacity(0.9)
                            .offset(x: geo.size.width * 0.28)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    #if os(tvOS)
    private var leadingFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .white.opacity(0), location: 0),
                .init(color: .white.opacity(0), location: 0.12),
                .init(color: .white.opacity(0.08), location: 0.38),
                .init(color: .white.opacity(0.65), location: 0.7),
                .init(color: .white.opacity(0.95), location: 1)
            ],
            startPoint: .leading, endPoint: .trailing)
    }

    private var bottomFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .white, location: 0.55),
                .init(color: .white.opacity(0), location: 1)
            ],
            startPoint: .top, endPoint: .bottom)
    }
    #endif

    private var metaParts: [String] {
        var parts: [String] = []
        if !recording.channelName.isEmpty { parts.append(recording.channelName) }
        parts.append(DVRFormat.dateRange(recording.shownStart, recording.shownEnd))
        if recording.isInProgress {
            let sec = max(0, Date().timeIntervalSince(recording.effectiveStart))
            parts.append("\(DVRFormat.duration(seconds: sec)) recorded")
        } else if let se = recording.displaySeasonEpisode {
            parts.append("S\(se.season) E\(se.episode)")
        } else {
            parts.append(DVRFormat.duration(seconds: recording.shownDurationSeconds))
        }
        if let r = recording.contentRating, !r.isEmpty { parts.append(r) }
        // On this device, but its file is gone: say so (Delete from Device stays).
        if recording.isLocalFileMissing { parts.append("File missing") }
        return parts
    }

    private var copy: some View {
        VStack(alignment: .leading, spacing: copySpacing) {
            if recording.isInProgress {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 10, height: 10)
                    Text("Recording now")
                }
                .scaledFont(.system(size: metaSize - 2, weight: .bold))
                .foregroundColor(.red)
            }
            // The page's "Continue Watching" section header above the hero
            // replaces the in-card label (Logan 2026-09-11).
            Text(recording.programTitle.isEmpty ? "Recording" : recording.programTitle)
                .scaledFont(titleFont)
                .foregroundColor(.textPrimary)
                .lineLimit(textScale > 1.1 ? 1 : 2)
            if let sub = recording.subTitle, !sub.isEmpty {
                Text(sub)
                    .scaledFont(.system(size: metaSize + 2, weight: .semibold))
                    .foregroundColor(.textPrimary.opacity(0.9))
                    .lineLimit(1)
            }
            #if os(tvOS)
            HStack(spacing: 10) {
                ForEach(Array(metaParts.enumerated()), id: \.offset) { idx, part in
                    if idx > 0 { Text("·").foregroundColor(Color.contrastText(.textTertiary)) }
                    Text(part)
                }
            }
            .scaledFont(.system(size: metaSize, weight: .medium).subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
            #else
            // Phone: the channel on its own line, the rest on one line
            // (one HStack wrapped the date mid-range, 2026-09-05).
            VStack(alignment: .leading, spacing: 2) {
                if !recording.channelName.isEmpty {
                    Text(recording.channelName).lineLimit(1)
                }
                Text(metaParts.filter { $0 != recording.channelName }.joined(separator: " · "))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .scaledFont(.system(size: metaSize, weight: .medium).subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
            #endif
            #if os(tvOS)
            if !recording.programDescription.isEmpty {
                Text(recording.programDescription)
                    .scaledFont(.bodySmall.subtext())
                    .foregroundColor(Color.contrastText(.textPrimary.opacity(0.85)))
                    .lineLimit(textScale * subtextScale > 1.25 ? 1 : (textScale * subtextScale > 1.0 ? 2 : 3))
                    .frame(maxWidth: 560, alignment: .leading)
            }
            #endif
            actions
        }
        .padding(copyInset)
        #if os(tvOS)
        .frame(maxWidth: 760, alignment: .leading)
        #else
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    /// Secondary hero buttons are icon-only circles on the phone, labelled
    /// pills on tvOS (same rule as MoviesHeroCard).
    private func secondaryTitle(_ title: String) -> String {
        #if os(tvOS)
        return title
        #else
        return ""
        #endif
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if recording.isInProgress {
                if canPlay {
                    focusable(MoviesHeroButton(title: "Watch from Start", systemImage: "play.fill",
                                               isPrimary: true, action: onPrimary), role: "primary")
                    focusable(MoviesHeroButton(title: "Jump to Live", systemImage: "dot.radiowaves.left.and.right",
                                               isPrimary: false, action: onSecondary), role: "secondary")
                }
                if canManage {
                    focusable(MoviesHeroButton(title: "Stop Recording", systemImage: "stop.fill",
                                               isPrimary: !canPlay, action: onStop), role: canPlay ? "stop" : "primary")
                }
            } else if canPlay {
                // Not for a file that is gone (shown as missing in the meta line).
                focusable(MoviesHeroButton(title: progress > 0 ? "Resume" : "Play", systemImage: "play.fill",
                                           isPrimary: true, action: onPrimary), role: "primary")
                if progress > 0 {
                    // iPhone: icon circle like the Movies / TV Shows hero and
                    // the Android DVR card (Logan 2026-09-09); tvOS keeps the
                    // labelled pill.
                    focusable(MoviesHeroButton(title: secondaryTitle("Play from Beginning"), systemImage: "gobackward",
                                               isPrimary: false, action: onSecondary), role: "secondary")
                }
            }
            // Details on every card, deck included (was hidden in the phone
            // decks; Android and the Movies hero always show it).
            if let onInfo {
                focusable(MoviesHeroButton(title: secondaryTitle("Details"), systemImage: "info.circle",
                                           isPrimary: false, action: onInfo), role: "details")
            }
            focusable(MoviesHeroButton(title: "", systemImage: "ellipsis",
                                       isPrimary: false, action: { showOptions = true }), role: "options")
        }
        .padding(.top, 4)
        .confirmationDialog("Options", isPresented: $showOptions, titleVisibility: .hidden) { menu() }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    @ViewBuilder
    private func focusable<V: View>(_ view: V, role: String) -> some View {
        #if os(tvOS)
        if let focusBinding {
            view.focused(focusBinding, equals: focusPrefix.map { "\($0)|\(role)" } ?? role)
        } else {
            view
        }
        #else
        view
        #endif
    }

    private var copySpacing: CGFloat {
        #if os(tvOS)
        return 12
        #else
        return 6
        #endif
    }
}

#if os(tvOS)
private struct DVRHeroFocusBindingKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: FocusState<String?>.Binding? = nil
}

extension EnvironmentValues {
    var dvrHeroFocusBinding: FocusState<String?>.Binding? {
        get { self[DVRHeroFocusBindingKey.self] }
        set { self[DVRHeroFocusBindingKey.self] = newValue }
    }
}

extension View {
    func focusedDVRHero(_ binding: FocusState<String?>.Binding) -> some View {
        environment(\.dvrHeroFocusBinding, binding)
    }
}
#endif

// MARK: - Card

/// 16:9 recording card: art (server, EPG, TMDB or TheSportsDB; channel
/// logo when none), REC / Scheduled badge, channel logo bottom-left,
#if os(iOS)
/// Phone library tile: a 2:3 poster (TMDB or the library's, channel logo
/// when neither exists), REC badge, progress bar, title and meta below,
/// like the Movies grid (Logan 2026-09-05).
struct DVRPosterCard: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @Environment(\.aerioTextScale) private var textScale
    let recording: Recording
    var headers: [String: String] = [:]
    var progress: Double = 0
    @ObservedObject private var art = DVRArtResolver.shared

    private var posterURL: URL? { recording.posterURL.flatMap { URL(string: $0) } }
    private var logoURL: URL? { recording.channelLogoURL.flatMap { URL(string: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            poster
                .aspectRatio(2/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            // Centered under the poster like the Movies cards (Logan 2026-09-10).
            VStack(alignment: .center, spacing: 2) {
                Text(recording.programTitle.isEmpty ? "Recording" : recording.programTitle)
                    .scaledFont(.labelSmall)
                    .foregroundColor(.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .frame(height: TextScale.grow(34, textScale), alignment: .top)
                Text(meta)
                    .scaledFont(.system(size: 11).subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
        }
        .contentShape(Rectangle())
    }

    private var meta: String {
        var parts = [DVRFormat.day(recording.shownStart)]
        if recording.isInProgress {
            parts.append("Recording")
        } else if recording.isUpcoming {
            parts.append(DVRFormat.time(recording.scheduledStart))
        } else {
            parts.append(DVRFormat.duration(seconds: recording.shownDurationSeconds))
        }
        if let se = recording.displaySeasonEpisode { parts.append("S\(se.season) E\(se.episode)") }
        return parts.joined(separator: " · ")
    }

    private var poster: some View {
        Color.cardBackground
            .overlay {
                if let posterURL {
                    AuthPosterImage(url: posterURL, headers: headers, placeholder: .cardBackground, maxPixel: 500)
                        .aspectRatio(contentMode: .fill)
                } else if let logoURL {
                    AuthPosterImage(url: logoURL, headers: headers, placeholder: .clear, maxPixel: 240)
                        .aspectRatio(contentMode: .fit)
                        .padding(18)
                } else {
                    NoPosterPlaceholder()
                }
            }
            .clipped()
        .overlay(alignment: .topLeading) {
            if recording.isInProgress {
                HStack(spacing: 3) {
                    Circle().fill(Color.red).frame(width: 5, height: 5)
                    Text("REC").scaledFont(.system(size: 9, weight: .heavy))
                }
                .foregroundColor(.red)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.7)))
                .padding(5)
            } else if recording.status == .failed {
                // An on-device recording that captured nothing: the REC
                // badge's red on black, as Android's poster card shows it.
                Text("Failed").scaledFont(.system(size: 9, weight: .heavy))
                    .foregroundColor(.red)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.7)))
                    .padding(5)
            } else if recording.isLocalFileMissing {
                // A finished on-device recording whose file is gone: white on
                // grey at 85%, as Android's poster card and the iPad rail and
                // Apple TV card show it.
                Text("Missing").scaledFont(.system(size: 9, weight: .heavy))
                    .foregroundColor(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.85)))
                    .padding(5)
            }
        }
        .overlay(alignment: .bottom) {
            if progress > 0 {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.black.opacity(0.45))
                        Rectangle().fill(Color.accentPrimary).frame(width: g.size.width * progress)
                    }
                }
                .frame(height: 3)
            }
        }
    }
}
#endif

/// duration bottom-right, progress bar, centred title and meta below.
struct DVRRecordingCard: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let recording: Recording
    var headers: [String: String] = [:]
    var progress: Double = 0
    @ObservedObject private var art = DVRArtResolver.shared

    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    private let corner: CGFloat = 12
    private let titleSize: CGFloat = 22
    private let metaSize: CGFloat = 18
    private let badgeSize: CGFloat = 16
    #else
    private let corner: CGFloat = 10
    private let titleSize: CGFloat = 14
    private let metaSize: CGFloat = 12
    private let badgeSize: CGFloat = 11
    #endif

    private var artworkURL: URL? { (recording.backdropURL ?? recording.posterURL).flatMap { URL(string: $0) } }
    private var logoURL: URL? { recording.channelLogoURL.flatMap { URL(string: $0) } }
    private var isLive: Bool {
        recording.isInProgress || (recording.isUpcoming && recording.effectiveStart <= Date() && Date() < recording.effectiveEnd)
    }

    var body: some View {
        VStack(spacing: 8) {
            artworkBlock
            VStack(spacing: 2) {
                Text(recording.programTitle.isEmpty ? "Recording" : recording.programTitle)
                    .scaledFont(.system(size: titleSize, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .lineLimit(1)
                Text(metaLine)
                    .scaledFont(.system(size: metaSize).subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .lineLimit(1)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
    }

    private var metaLine: String {
        if let sub = recording.subTitle, !sub.isEmpty {
            if let se = recording.displaySeasonEpisode { return "S\(se.season) E\(se.episode) · \(sub)" }
            return sub
        }
        if let se = recording.displaySeasonEpisode { return "S\(se.season) E\(se.episode)" }
        if recording.isUpcoming { return DVRFormat.dateRange(recording.scheduledStart, recording.scheduledEnd) }
        return DVRFormat.day(recording.shownStart)
    }

    private var artworkBlock: some View {
        // The 16:9 base owns the size; the art is an overlay clipped to it
        // (a filled image inside the stack made the card take the image's
        // own aspect, Logan 2026-09-05).
        Color.cardBackground
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay { artLayer }
            .overlay(alignment: .bottom) { bottomBand }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(alignment: .topLeading) { badge }
            #if os(tvOS)
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(Color.accentPrimary, lineWidth: isFocused ? 4 : 0)
            )
            #endif
    }

    @ViewBuilder
    private var artLayer: some View {
        GeometryReader { g in
            if let url = artworkURL {
                AuthPosterImage(url: url, headers: headers, placeholder: .cardBackground, maxPixel: 800)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: g.size.width, height: g.size.height)
                    .clipped()
            } else if let logoURL {
                AuthPosterImage(url: logoURL, headers: headers, placeholder: .clear, maxPixel: 400)
                    .aspectRatio(contentMode: .fit)
                    .padding(28)
                    .opacity(0.9)
                    .frame(width: g.size.width, height: g.size.height)
            } else {
                NoPosterPlaceholder()
                    .frame(width: g.size.width, height: g.size.height)
            }
        }
    }

    /// Bottom band so the logo and duration read on any art.
    private var bottomBand: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0), location: 0),
                    .init(color: .black.opacity(0.75), location: 1)
                ],
                startPoint: .top, endPoint: .bottom)
            .frame(height: bandHeight)
            HStack(alignment: .bottom) {
                if artworkURL != nil, let logoURL {
                    AuthPosterImage(url: logoURL, headers: headers, placeholder: .clear, maxPixel: 200)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: logoWidth, height: logoWidth * 0.5, alignment: .leading)
                } else if artworkURL != nil, !recording.channelName.isEmpty {
                    Text(recording.channelName)
                        .scaledFont(.system(size: badgeSize, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(durationText)
                    .scaledFont(.system(size: badgeSize, weight: .semibold))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, progress > 0 ? 12 : 10)
            if progress > 0 {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.white.opacity(0.25))
                        Rectangle().fill(Color.accentPrimary).frame(width: g.size.width * progress)
                    }
                }
                .frame(height: 4)
            }
        }
    }

    private var bandHeight: CGFloat {
        #if os(tvOS)
        return 90
        #else
        return 56
        #endif
    }

    private var logoWidth: CGFloat {
        #if os(tvOS)
        return 72
        #else
        return 48
        #endif
    }

    private var durationText: String {
        if recording.isInProgress {
            return DVRFormat.duration(seconds: max(0, Date().timeIntervalSince(recording.effectiveStart)))
        }
        if recording.isUpcoming { return DVRFormat.time(recording.scheduledStart) }
        return DVRFormat.duration(seconds: recording.shownDurationSeconds)
    }

    @ViewBuilder
    private var badge: some View {
        if isLive {
            HStack(spacing: 6) {
                Circle().fill(Color.white).frame(width: 7, height: 7)
                Text("REC")
            }
            .scaledFont(.system(size: badgeSize, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.red))
            .padding(10)
        } else if recording.isUpcoming {
            HStack(spacing: 6) {
                Image(systemName: "clock.fill")
                Text(DVRFormat.day(recording.scheduledStart))
            }
            .scaledFont(.system(size: badgeSize, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .padding(10)
        } else if recording.status == .failed {
            // An on-device recording that captured nothing (Android's TV
            // card: "Failed" on red), ahead of Missing and Partial.
            Text("Failed")
                .scaledFont(.system(size: badgeSize, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.red.opacity(0.85)))
                .padding(10)
        } else if recording.isLocalFileMissing {
            Text("Missing")
                .scaledFont(.system(size: badgeSize, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.gray.opacity(0.85)))
                .padding(10)
        } else if recording.status == .interrupted {
            Text("Partial")
                .scaledFont(.system(size: badgeSize, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.orange.opacity(0.85)))
                .padding(10)
        }
    }
}

// MARK: - Formatting

enum DVRFormat {
    static func duration(seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes >= 60 {
            let m = minutes % 60
            return m == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(m) min"
        }
        return "\(max(1, minutes)) min"
    }

    /// Honours the app's 12/24-hour setting like every other clock.
    static func time(_ date: Date) -> String {
        ClockFormat.short().string(from: date)
    }

    /// "Today", "Tomorrow", "Yesterday", else "Sep 5".
    static func day(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let f = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? dayFormatter : dayYearFormatter
        return f.string(from: date)
    }

    // Built once (#127): `day` used to allocate a DateFormatter per card on
    // every body pass. Main-thread use only, like every caller of `day`.
    nonisolated(unsafe) private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d")
        return f
    }()
    nonisolated(unsafe) private static let dayYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMM d yyyy")
        return f
    }()

    static func dateRange(_ start: Date, _ end: Date) -> String {
        "\(day(start)) \(time(start)) to \(time(end))"
    }
}


/// Phone rail state, published to the rail overlay only (declared for both
/// platforms: the scroll holder that owns it is shared).
final class DVRPhoneRailState: ObservableObject {
    @Published var visible = false
    @Published var top: CGFloat = 0
}

#if os(iOS)

/// The phone rail overlay: stays mounted, fades with a local animation,
/// and is the only view that observes DVRPhoneRailState, so a visibility
/// flip re-renders this overlay and nothing else.
private struct DVRPhoneRail: View {
    @ObservedObject var state: DVRPhoneRailState
    let letters: Set<String>
    let railWidth: CGFloat
    let boxWidth: CGFloat
    let boxHeight: CGFloat
    let onSelect: (String) -> Void

    var body: some View {
        AlphabetRail(available: letters, onSelect: onSelect)
            .frame(width: railWidth)
            // Fixed-height box + padding: an offset rail's taps fell through
            // to the grid (Logan 2026-09-05).
            .padding(.top, max(0, (boxHeight - AlphabetRail.totalHeight) / 2) + state.top)
            .frame(width: boxWidth, height: boxHeight, alignment: .topTrailing)
            .clipped()
            .padding(.trailing, 2)
            .opacity(state.visible ? 1 : 0)
            .allowsHitTesting(state.visible)
            .animation(.easeInOut(duration: 0.25), value: state.visible)
            .ignoresSafeArea(.container, edges: .top)
    }
}
#endif

// MARK: - Segment Pill (shared iOS + tvOS)

/// Pill-style tab selector used by both the DVR tab (Scheduled /
/// Recording / Completed) and the On Demand tab (Movies / Series) so
/// every top-level in-tab segment selector in the app looks the same.
///
/// Rendering goes through a custom `ButtonStyle` that reads
/// `@Environment(\.isFocused)` directly, this is the only way on tvOS
/// to get the pill's custom focus treatment (accent stroke + scale)
/// WITHOUT the default system white halo and WITHOUT triggering the
/// `_UIReplicantView as a subview of UIHostingController.view`
/// warning that bare `.focusable() + .onTapGesture` produces.
///
/// Non-private so the On Demand tab and Movies' provider row reuse it.
/// Moved here from MyRecordingsView.swift when that unused view was
/// removed (2026-11-13).
struct DVRSegmentPill: View {
    let label: String
    /// Optional tally shown as a dim trailing number instead of the old
    /// "(0)" suffix, which pushed the label onto a second line at
    /// iPhone width. Callers that pass no count are unchanged.
    var count: Int? = nil
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(label)
                if let count {
                    Text("\(count)")
                        .monospacedDigit()
                        .opacity(0.65)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(DVRSegmentPillButtonStyle(isSelected: isSelected))
    }
}

// MARK: tvOS pill style, focusable, custom stroke, scale bump

#if os(tvOS)
private struct DVRSegmentPillButtonStyle: ButtonStyle {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let isSelected: Bool
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let focused = isFocused
        return configuration.label
            .scaledFont(.system(size: 22, weight: .medium))
            // Phase 3: focus no longer flips the label to bright white;
            // the accent ring is the focus visual.
            .foregroundColor(isSelected ? .appBackground : .textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 26)
            .padding(.vertical, 13)
            .background(
                Capsule()
                    .fill(isSelected ? Color.accentPrimary : Color.elevatedBackground)
            )
            .overlay(
                Capsule()
                    .strokeBorder(focused ? Color.accentPrimary : Color.clear,
                                  lineWidth: SettingsMetrics.tvFocusRingWidth)
            )
            .opacity(focused ? 1.0 : (isSelected ? 1.0 : 0.85))
            .animation(.easeInOut(duration: 0.15), value: focused)
    }
}
#endif

// MARK: iOS pill style, plain tappable capsule, no focus state

#if os(iOS)
private struct DVRSegmentPillButtonStyle: ButtonStyle {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // Phase 3: one step down from 15 pt so a counted pill
            // ("Completed 12") stays on one line at iPhone width.
            .scaledFont(.system(size: 14, weight: .medium))
            .foregroundColor(isSelected ? .appBackground : .textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(isSelected ? Color.accentPrimary : Color.elevatedBackground)
            )
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}
#endif

// MARK: - DEBUG fixture

#if DEBUG
/// DEBUG-only DVR load fixture (jonzey231/AerioTV#127): launch with
/// `-AerioDVRFixture 200` to show the DVR tab with that many generated
/// recordings and no server at all, so the tab's focus and scroll cost can
/// be measured on a simulator. Everything lives in an in-memory SwiftData
/// container handed to DVRView only: nothing is written to the app's store,
/// nothing touches the network (the art resolver and the reconcile skip the
/// fixture server), and the next launch without the argument shows the
/// user's own data untouched. Compiled out of Release.
@MainActor
enum DVRFixture {
    static let serverID = UUID(uuidString: "00000000-0000-4000-8000-0000000DF127")!

    /// Recording count from the launch argument (argument domain only, never
    /// persisted); nil when the fixture is off.
    static let count: Int? = {
        let n = UserDefaults.standard.integer(forKey: "AerioDVRFixture")
        return n > 0 ? min(n, 2000) : nil
    }()

    static var isActive: Bool { count != nil }

    static func isFixture(_ serverID: String) -> Bool { serverID == Self.serverID.uuidString }

    static let container: ModelContainer? = {
        guard let count else { return nil }
        let schema = Schema([ServerConnection.self, ChannelGroup.self, Channel.self, EPGProgram.self,
                             M3UPlaylist.self, EPGSource.self, WatchProgress.self, WatchlistEntry.self,
                             Recording.self])
        guard let container = try? ModelContainer(
            for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)) else { return nil }
        let ctx = container.mainContext
        let server = ServerConnection(name: "DVR Fixture", type: .dispatcharrAPI, baseURL: "")
        server.id = serverID
        ctx.insert(server)
        for rec in makeRecordings(count) { ctx.insert(rec) }
        try? ctx.save()
        debugLog("[DVR-FIXTURE] in-memory store with \(count) recording(s)")
        return container
    }()

    private static let titleA = ["Copper", "Silent", "Northern", "Hollow", "Bright", "Velvet", "Iron", "Paper",
                                 "Amber", "Quiet", "Crimson", "Hidden", "Open", "Little", "Golden", "Distant",
                                 "Winter", "Glass", "Second", "Wild"]
    private static let titleB = ["Lantern", "Harbor", "Orchard", "Garden", "Kitchen", "Valley", "Workshop",
                                 "Frontier", "Archive", "Station", "Signal", "Lighthouse", "Meadow", "Circuit",
                                 "Atlas", "Bridge", "Canyon", "Journey"]
    private static let channels = ["Riverbend One", "Meridian Plus", "Northwind 4", "Lakeside East",
                                   "Cedar Valley 7", "Harborview HD", "Pinecrest 12", "Summit Two",
                                   "Bluewater 9", "Oakridge Classic"]
    private static let categories = ["Drama", "Comedy", "Documentary", "Movie", "Kids", "Reality", "Mystery",
                                     "Cooking", "Travel", "Animation"]
    private static let subtitles = ["The Long Road", "First Light", "A New Plan", "Lost and Found",
                                    "Homecoming", "The Last Page", "Small Hours", "Turning Point"]

    private static func makeRecordings(_ count: Int) -> [Recording] {
        let now = Date()
        let hour: TimeInterval = 3600
        var out: [Recording] = []
        for i in 0..<count {
            let title = "The \(titleA[i % titleA.count]) \(titleB[(i * 7 / 3) % titleB.count])"
            let channel = channels[(i * 3) % channels.count]
            let category = categories[(i * 5) % categories.count]
            let isMovie = category == "Movie"
            let length: TimeInterval = isMovie ? 2 * hour : (i % 3 == 0 ? hour : hour / 2)
            // Roughly 35% completed, 60% scheduled, a few recording now, a
            // few interrupted or failed.
            let bucket = i % 20
            let status: RecordingStatus
            let start: Date
            switch bucket {
            case 0: status = .recording; start = now.addingTimeInterval(-length / 3)
            case 1: status = i % 40 == 1 ? .interrupted : .failed
                start = now.addingTimeInterval(-Double(i + 3) * 5 * hour)
            case 2...8: status = .completed; start = now.addingTimeInterval(-Double(i + 2) * 3 * hour)
            default: status = .scheduled; start = now.addingTimeInterval(Double(i + 1) * 2 * hour)
            }
            let rec = Recording(
                channelID: "fixture-\(i % channels.count)",
                channelName: channel,
                programTitle: title,
                programDescription: "An invented \(category.lowercased()) program generated for the DVR fixture, item \(i). "
                    + "It has a description long enough to wrap onto a few lines in Program Info.",
                scheduledStart: start,
                scheduledEnd: start.addingTimeInterval(length),
                destination: .dispatcharrServer,
                status: status,
                remoteRecordingID: 900_000 + i,
                dispatcharrFileURL: "/api/channels/recordings/\(900_000 + i)/file/",
                fileSizeBytes: status == .completed ? Int64(1_000_000_000 + i) : 0,
                serverID: serverID.uuidString,
                failureReason: status == .failed ? "No data was written" : nil)
            rec.epgCategory = category
            if !isMovie {
                rec.seasonNumber = 1 + i % 6
                rec.episodeNumber = 1 + i % 22
                rec.subTitle = subtitles[i % subtitles.count]
            }
            // Distinct creation order so the @Query sort is stable.
            rec.createdAt = now.addingTimeInterval(-Double(i))
            out.append(rec)
        }
        return out
    }
}
#endif

extension View {
    /// DEBUG builds launched with `-AerioDVRFixture N` hand DVRView the
    /// fixture's in-memory store; every other build is unchanged.
    @ViewBuilder
    func dvrFixtureContainer() -> some View {
        #if DEBUG
        if let container = DVRFixture.container {
            self.modelContainer(container)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

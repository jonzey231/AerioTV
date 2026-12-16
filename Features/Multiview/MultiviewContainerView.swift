import SwiftUI

/// Root view of the multiview experience. Composites:
/// - `MultiviewLayoutView` for the animated grid of `MultiviewTileView`s
///   (replaced with a single expanded tile when `fullscreenTileID` is
///   set).
/// - `MultiviewTransportBar` docked at the bottom.
/// - Channel-picker sheet (placeholder here, the real one lands in
///   Phase 5 as `AddToMultiviewSheet`).
/// - Relocate-mode banner (tvOS only, when a tile is being moved).
///
/// Wiring:
/// - Tap "Exit" in the transport bar → `PlayerSession.exit()` which
///   resets the tile list + flips mode back to `.idle`. The parent
///   view (HomeView's mode branch, Phase 4) then tears this view down
///   and shows the Live TV guide.
/// - Tap "Add Tile" → presents the add sheet.
/// - `.focusSection()` on the grid container so tvOS D-pad doesn't
///   escape to the tab bar mid-grid (see plan's focus-engine note).
struct MultiviewContainerView: View {
    /// The N>=2 bottom transport bar (counter, + and X). tvOS dropped it
    /// 2026-10-11 (Menu confirms exit, Add Channel is in the tile menu).
    #if os(tvOS)
    private static let showsGridTransportBar = false
    #else
    private static let showsGridTransportBar = true
    #endif
    @ObservedObject private var store = MultiviewStore.shared
    @ObservedObject private var session = PlayerSession.shared
    /// Watched so the tvOS tile focus can be released the instant
    /// the user minimizes to the corner. The @FocusState binding
    /// below (`focusedTileID`) pins focus to the audio tile during
    /// normal playback, on minimize we explicitly clear it so the
    /// tile drops out of the focus engine's consideration and focus
    /// flows to the guide beneath. Without this observer the
    /// binding stays stale and focus stays trapped in the corner.
    @ObservedObject private var nowPlaying = NowPlayingManager.shared
    #if os(iOS)
    /// Phone-side Multiview composite (2026-10-06): an AirPlay composite is
    /// carried by a hidden tile playing the composite TS.
    @ObservedObject private var mvComposite = MultiviewCompositeSession.shared
    /// iPhone Duo half folded (tabletop): the fold under the sole player.
    @ObservedObject private var halfFold = HalfFoldPlayerState.shared
    @StateObject private var compositeProgress = PlayerProgressStore()
    #endif

    /// Round 9: while a phone composite feeds a receiver the tiles stay in
    /// the grid branch at one tile, so the remaining tile is not re-mounted
    /// (a re-mount restarts its player and ingest, and the composite's
    /// picture of it would hold for the channel's first-byte time).
    private var compositeKeepsGrid: Bool {
        #if os(iOS)
        mvComposite.isActive
        #else
        false
        #endif
    }

    /// When `true`, the add-channel sheet is presented. Wired to the
    /// transport bar's "Add Tile" button.
    @State private var showAddSheet: Bool = false
    // Per-tile menu panel + native Switch Stream dialog (2026-08-28).
    @State private var switchDialogVisible = false
    @State private var switchDialogOptions: [SwitchStreamFlow.Option] = []
    @State private var switchDialogChannelName = ""
    @State private var switchDialogUUID = ""
    @State private var switchDialogError = false
    /// The failure line for the "Stream Not Switched" alert (denial, HTTP
    /// failure, or unconfirmed), worded like the player path.
    @State private var switchDialogErrorMessage = SwitchStreamFlow.switchNotConfirmedMessage

    /// Presentation for the Swap Stream picker. There is no separate
    /// Bool: the store's `pendingSwapTileID` IS the state, so the tile
    /// menu can raise the picker from anywhere in the tree by setting
    /// it, and dismissing clears the target in the same gesture.
    private var swapSheetBinding: Binding<Bool> {
        Binding(
            get: { store.pendingSwapTileID != nil },
            set: { if !$0 { store.pendingSwapTileID = nil } }
        )
    }

    /// When `true`, the exit-confirmation dialog is presented. Set by
    /// the second Menu/Back press (first press summons the chrome;
    /// second press prompts for confirmation instead of exiting
    /// immediately, prevents accidental fat-thumb Menu-spams from
    /// nuking the user's carefully arranged multiview).
    ///
    /// The dialog's wording + action differ by tile count:
    ///   - N=1 on unified path: "Exit playback?" → `session.stop()`
    ///   - N>=2 (or legacy)  : "Exit multiview?" → collapse to the
    ///     audio tile via `exitMultiviewKeepingAudioTile()` (unified
    ///     stays in the container at N=1; legacy swaps to PlayerView).
    @State private var showExitConfirmation: Bool = false
    /// Exit dialog logging: what presented it, and which button closed it
    /// (nil when the system dismissed it, i.e. Menu).
    @State private var exitDialogSource = ""
    @State private var exitDialogDismissReason: String?

    /// When `true` at N=1 on the unified path, the Options panel
    /// (audio / subtitles / sleep timer / stream info) is overlaid
    /// above the tile. Wired to the Options pill in
    /// `PlaybackChromeOverlay`. Declared cross-platform (not behind
    /// `#if os(tvOS)`) because the `PlaybackChromeOverlay` struct
    /// signature needs a non-optional Binding at compile time; iOS
    /// simply never flips the flag so the panel never mounts (and
    /// the panel itself is wrapped in `#if os(tvOS)` anyway).
    @State private var showTVOptions: Bool = false

    /// Presents the `RecordProgramSheet` for the audio tile's
    /// currently-playing program. Triggered by the Record pill in
    /// the tvOS bottom chrome / the iOS record button, so the user
    /// can schedule a recording without going back to the guide
    /// and long-pressing. Only effective when the audio tile has a
    /// non-nil `currentProgram` (EPG data loaded), the pill itself
    /// is gated on that condition.
    @State private var showRecordSheet: Bool = false

    /// iOS ONLY: presents `SwitchStreamView` as a `.sheet` (flipped by the
    /// iOS overflow menu via `PlaybackChromeOverlay`).
    @State private var showSwitchStream: Bool = false

    /// tvOS ONLY: the Switch Stream picker is a SECOND PAGE inside the
    /// Options-panel presentation (`showTVOptions`), not a separate overlay
    /// so it inherits the panel's proven focus trap and touches none of
    /// the bottom-chrome focus/pin machinery. True = show the stream list
    /// in place of the options list while `showTVOptions` stays true.
    @State private var streamPickerVisible: Bool = false
    /// A Switch Stream row is lifted for reordering: Back belongs to the
    /// picker (it cancels the move), not to the panel ladder.
    @State private var switchStreamRowLifted = false

    #if os(tvOS)
    /// tvOS ONLY: the shared D-pad left/right scrub for live rewind and
    /// catch-up (chrome hidden, N=1). Steps a preview, commits one seek
    /// through the audio tile's per-mode `seekAction`; `active` mounts
    /// the band-only scrub HUD over the video.
    @StateObject private var dpadScrub = DpadScrubController()

    /// tvOS ONLY: repeat loop driven by `ScrubHoldDetector`, SwiftUI
    /// move commands never autorepeat on a held d-pad edge, so holds
    /// are recognized in UIKit and this task steps the scrub every
    /// 150ms until release.
    @State private var scrubHoldTask: Task<Void, Never>? = nil
    #endif

    /// In-session Switch Stream selection, kept here (not in the picker,
    /// which is recreated each open) so re-opening the picker shows the
    /// stream the user actually switched to, `/status.stream_id` goes
    /// stale right after a switch, so it can't be trusted on re-open.
    /// Keyed by channel uuid; a channel change makes it resolve to nil.
    @State private var switchedStreamChannelUUID: String?
    @State private var switchedStreamID: Int?

    /// Sleep-timer state for the Options panel. Lives on the
    /// container so it survives panel dismissals and is shared
    /// between the timer-countdown loop and the Options UI. Was
    /// previously owned by `PlayerRootView`; ported as part of the
    /// PlayerView chrome absorb.
    @State private var sleepTimerEnd: Date? = nil

    /// Stream-info overlay toggle for the Options panel. Same
    /// rationale as `sleepTimerEnd`: container-owned so the panel
    /// binding + future stream-info overlay mount stay in sync.
    /// Phase C.6 mounts the actual overlay; for now the Options
    /// panel's toggle flips this flag with no visible effect in
    /// the unified path (still fires in the legacy path's
    /// `PlayerView`, which is unaffected).
    @State private var showStreamInfo: Bool = false

    #if os(tvOS)
    /// tvOS N=1 chrome focus targets. Binding flows into
    /// `PlaybackBottomChrome_tvOS` so the Options / Add Stream
    /// pills can opt into named focus via `.focused(_:equals:)`.
    /// Driven by the chrome-visibility observer below: when chrome
    /// appears, we set this to `.addStream` so focus moves onto the
    /// "+" pill immediately. Freyguy1975 (Discord 2026-05-11) flagged
    /// that pressing Menu/Back from a left-positioned tile and then
    /// D-pad-down required an additional arrow-right to reach "+",
    /// because tvOS's spatial focus routing lands on the leftmost
    /// pill (Options) by default. Jumping focus straight to the
    /// rightmost pill collapses that into a single Menu/Back press
    /// and matches Freyguy's intent of using the chrome primarily
    /// to extend into multiview. Options / Record stay reachable
    /// via D-pad-left from the "+" landing position. Resets to `nil`
    /// (implicit fallback to the tile's `prefersDefaultFocus`) when
    /// the chrome fades back out.
    enum ChromeFocusTarget: Hashable {
        case options, addStream, record
        // Connection-issue Retry (2026-07-12): focusable re-tune in the
        // standard controls while a live stream is unavailable.
        case retry
        // Live Rewind transport (task #144)
        case rewind30, playPause, forward30, goLive
        // The timeline band itself (task #147 follow-up): D-pad UP
        // from the transport cells focuses it; left/right there
        // scrubs with the preview visible on the band.
        case timeline
    }
    @FocusState private var focusedChrome: ChromeFocusTarget?

    /// Tile-level focus state, keyed on tile id. Used ONLY to pin
    /// focus to the relocating tile while Move-Tile mode is active,
    /// the context menu's "Move Tile" action dismisses the menu and
    /// tvOS re-evaluates focus, which (via `prefersDefaultFocus` on
    /// the audio tile) steals focus off the intended target. That
    /// means D-pad presses end up on the wrong tile's `.onMoveCommand`
    /// and the guard `relocatingTileID == tile.id` silently fails, so
    /// swaps never happen. Driving this `@FocusState` from the
    /// `relocatingTileID` change lets us explicitly re-focus the tile
    /// the user asked to move, and keeps the focus pinned there
    /// across subsequent swaps (the tile id doesn't change, only its
    /// array position, so the binding keeps tracking correctly).
    ///
    /// When relocate ends, we don't clear `focusedTileID`, letting
    /// the focus engine reclaim normal navigation keeps the UX
    /// natural (user exits relocate and focus is right where it was).
    @FocusState private var focusedTileID: String?
    #endif

    /// tvOS default-focus namespace. The audio tile opts into this
    /// so the first tvOS-focus pass when entering multiview lands on
    /// the seed / audio tile (the one the user was JUST watching)
    /// rather than letting the focus engine pick an arbitrary tile
    /// the add-sheet or the transport bar. Without this, the first
    /// thing that lights up can be "Add Tile", which reads as
    /// "do something new" when the user just wants to see their
    /// channel continue playing.
    #if os(tvOS)
    /// Namespace for `.prefersDefaultFocus` hints. The tile whose
    /// id matches `MultiviewStore.audioTileID` opts in, so when
    /// multiview appears tvOS lands focus on the seed / audio tile
    /// rather than picking an arbitrary focusable.
    @Namespace private var focusNS
    #endif

    /// Drives the 5-second auto-fade of multiview chrome (transport
    /// bar, audio badge on each tile, channel label on each tile).
    /// Owned here; injected into children via `.environmentObject`
    /// so the tile view + transport bar can read `isVisible` and
    /// call `reportInteraction()` from their button actions.
    @StateObject private var chromeState = MultiviewChromeState()

    /// Settings → Multiview → "Padding Between Tiles". true (the
    /// default as of v1.7.4) inserts an 8pt gap between tiles so each
    /// stream stands on its own; false keeps adjacent tiles meeting
    /// flush like the original multiview design.
    @AppStorage(multiviewTilePaddingKey)
    private var paddingEnabled: Bool = true

    /// Resolved spacing for the grid math, derived from the user's
    /// preference. 0pt is the legacy flush layout; 8pt is the
    /// "padded" layout (the default as of v1.7.4).
    private var tileSpacing: CGFloat { paddingEnabled ? 8 : 0 }

    /// Issue #48: the user-selected multiview layout shape (Default /
    /// Even Grid / Spotlight / Hero + Corner). Picked live from the player
    /// Options panel; `.auto` preserves the historical per-count layout.
    @AppStorage(MultiviewLayoutMode.storageKey)
    private var layoutMode: MultiviewLayoutMode = .auto

    /// v1.7.x: gates the Apple TV up/down d-pad channel-flip on
    /// single-tile (N=1) playback in the unified-multiview path.
    /// Default ON. Surfaced in Settings → App Behaviors → Apple TV
    /// Remote and shared with `PlayerView` via the same storage
    /// key so the user has one canonical preference.
    @AppStorage("appBehaviorsAppleTVChannelFlip")
    private var appleTVChannelFlip = true

    #if os(iOS)
    /// True while an In-Player edge slide owns the touch.
    @ObservedObject private var edgeAdjust = EdgeAdjustState.shared
    #endif

    #if os(tvOS)
    /// Remote Control #195: the player's Left-press "Channels" overlay
    /// (Apple GH #54 OSD side-menu) and the "Recently Watched" overlay.
    /// Both were fully built and waiting for a host; presses are
    /// suppressed at the container level while either is up (the
    /// overlays own their focus + Back).
    @State private var showChannelsOverlay = false
    @State private var showRecentsOverlay = false
    #endif

    /// The Channels or Recently Watched overlay is up. Its rows own the
    /// D-pad then, so Left/Right must not scrub the player underneath.
    private var playerOverlayOpen: Bool {
        #if os(tvOS)
        showChannelsOverlay || showRecentsOverlay
        #else
        false
        #endif
    }

    #if os(iOS)
    /// Top-strip swipe down (Logan 2026-09-14): how far the player follows
    /// the finger, and the container height the strip is measured against
    /// (the same local space the drag gestures report in).
    @State private var topStripDragOffset: CGFloat = 0
    @State private var containerHeight: CGFloat = 0

    /// The AirPlay composite's carrier: an ordinary live tile (its own
    /// TSHLSRemuxer, AirPlayTileDelivery and LAN playlist) on the composite
    /// loopback TS, invisible on the phone. It owns the AirPlay route
    /// (MultiviewCompositeTaps.ownsAirPlay) while the real tiles stay local.
    @ViewBuilder
    private var compositeAirPlayTile: some View {
        if let url = mvComposite.airPlayTileURL {
            AVPlayerMultiviewTile(
                tileID: MultiviewCompositeTaps.compositeTileID,
                streamURL: url,
                headers: [:],
                shouldPause: false,
                channelName: "Multiview",
                progressStore: compositeProgress,
                onEngineFallback: { reason in
                    debugLog("[MV-CAST] composite AirPlay tile failed (\(reason))")
                    MultiviewCompositeSession.shared.stop(detail: "airplay tile failed", endTransport: true)
                }
            )
            .frame(width: 2, height: 2)
            .opacity(0.01)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var topStripSwipeEligible: Bool {
        store.tiles.count == 1 && !nowPlaying.isMinimized
    }

    /// Commit of the top-strip swipe down. NowPlayingManager.minimize()
    /// routes by idiom: iPhone hides the host at once and starts system PiP
    /// (springs back fullscreen when PiP can't run); iPad takes the corner
    /// mini.
    private func performTopStripSwipeDown() {
        DebugLogger.shared.log(
            "[MV-Cmd] top-strip swipe down → minimize (iPhone = foreground PiP)",
            category: "Playback", level: .info
        )
        if store.vodSoloTile != nil { store.saveVODProgressNow() }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            topStripDragOffset = 0
        }
        NowPlayingManager.shared.minimize()
    }
    #endif

    var body: some View {
        // GH #71: digit keys tune the sole live tile through the same
        // path the Channels overlay pick uses (`tuneDirect`). Only the
        // full-screen single live tile listens; multiview grids, VOD
        // and the minimized mini-player leave digits alone.
        containerBody
            #if os(iOS)
            .offset(y: topStripDragOffset)
            .background(compositeAirPlayTile)
            // The fold comes from the system's reserved regions (Apple:
            // use the arrangement and region APIs for layout, never hinge
            // math). Read on the full-screen container, published once per change.
            .onGeometryChange(for: HalfFoldGeometry?.self) { HalfFoldGeometry.from($0) } action: { g in
                HalfFoldPlayerState.shared.update(g)
            }
            #endif
            // The Options panel (any page, Switch Stream included) owns the
            // remote while it is open: its rows take Select, and digits
            // typed there are not a channel (on Android the Options menu and
            // the Switch Stream sheet take the keys from the player).
            .channelNumberEntry(
                scope: .player,
                isActive: store.tiles.count == 1
                    && !nowPlaying.isMinimized
                    && (store.tiles.first?.kind ?? .live) == .live
                    && !showTVOptions,
                channels: { ChannelStore.shared.channels },
                onResolve: { item in
                    #if os(tvOS)
                    // A number entered over the Channels or Recently Watched
                    // overlay closes it, as a pick from its rows does
                    // (Android PlayerScreen closes both on a matched number).
                    if playerOverlayOpen {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChannelsOverlay = false
                            showRecentsOverlay = false
                        }
                    }
                    #endif
                    nowPlaying.tuneDirect(item)
                }
            )
    }

    @ViewBuilder
    private var containerBody: some View {
        // N=1 treatment, "this is effectively PlayerView", is
        // gated on the unified-playback feature flag. Without the
        // flag, legacy users can still hit N=1 (e.g. by removing a
        // tile from N=2 via its per-tile ×) and we MUST NOT change
        // their UX: leave transport bar visible, leave per-tile
        // chrome + close buttons in place, don't mount the new
        // overlay. The flag is the single contract that says
        // "the user has opted into the unified playback path."
        //
        // Phase C.4 lands the minimum overlay at N=1 (Close + `+`
        // on iOS, `+` pill on tvOS) for flag-on users only; Phase
        // C.6 adds scrubber, options panel, AirPlay, stream info,
        // mini-player.
        let unifiedPath = PlaybackFeatureFlags.useUnifiedPlayback
        let isSoleTile = unifiedPath && store.tiles.count == 1

        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                gridArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(iOS)
                    // Half folded: video only, above the fold (aspect fit
                    // by the tile). Padding, not a new container, so the
                    // player view is never rebuilt on a posture change.
                    .padding(.bottom, halfFoldVideoBottomInset)
                    #endif
                    // Edge-to-edge at every N. The previous
                    // `.padding(.horizontal, 16) / .padding(.top, 4)`
                    // at N>=2 was adding a visible gutter around the
                    // multiview grid that the user flagged as
                    // "padding between streams". With
                    // `MultiviewGridMath.defaultSpacing = 0` the
                    // tiles already sit flush against each other; the
                    // container now pushes that flush layout all the
                    // way to the screen edges too.
                    //
                    // v1.6.17, iPhone-only safe-area carve-out.
                    // Without this, the tiles slide under the notch /
                    // Dynamic Island in portrait and under the speaker
                    // cutout on the leading edge in landscape, eating
                    // into video content the user can't recover. iPad
                    // keeps the edge-to-edge behavior because its
                    // safe-area insets are zero in normal-window
                    // mode anyway. tvOS doesn't have a notch.
                    //
                    // The black background behind the grid still
                    // covers edge-to-edge (see ZStack outer
                    // `Color.black.ignoresSafeArea()`), so what the
                    // user sees during multiview on a notched iPhone
                    // is "tiles render inside the safe boundary,
                    // black fills the corners around them", same
                    // behaviour as iOS PiP or MapKit.
                    .modifier(MultiviewSafeAreaModifier(minimized: nowPlaying.isMinimized))
                    // v1.6.12 (GH #11 follow-up): disable the tile
                    // Button(s) while the TVOptions panel is open so
                    // D-pad-UP from the panel's first row can't
                    // escape to the tile above. Combined with the
                    // chrome-disable below this gives the panel a
                    // hard focus trap on every direction (no other
                    // focusable view exists outside the panel).
                    #if os(tvOS)
                    // The Channels / Recently Watched overlays need the same trap:
                    // Up from their first row otherwise lands on the tile, whose
                    // focus shows nothing, and no Down leads back to the list.
                    .disabled(showTVOptions || playerOverlayOpen || store.pendingStreamSwitchTileID != nil)
                    // tvOS N=1 chrome floats as a BOTTOM OVERLAY over the
                    // full-bleed video instead of an inline sibling that
                    // shrank the tile (Android-style, far less obtrusive).
                    // The overlay adds no layout height, so the video stays
                    // edge to edge. `.disabled(... || !chromeState.isVisible)`
                    // keeps the pills out of the focus engine while hidden
                    // (the old height-0 collapse did that; an opacity-0
                    // overlay would otherwise trap focus). Reveal is the
                    // Menu/Back button (handleMenuPress ->
                    // chromeState.reportInteraction()); focus is pulled to a
                    // pill by the existing focusedChrome redirect in
                    // .onChange(of: chromeState.isVisible). Hidden while
                    // minimized so the corner mini has zero focusable pills.
                    .overlay(alignment: .bottom) {
                        if isSoleTile && !nowPlaying.isMinimized {
                            PlaybackBottomChrome_tvOS(
                                store: store,
                                dpadScrub: dpadScrub,
                                showAddSheet: $showAddSheet,
                                showTVOptions: $showTVOptions,
                                showRecordSheet: $showRecordSheet,
                                focusedChrome: $focusedChrome
                            )
                            .opacity(chromeState.isVisible ? 1 : 0)
                            .animation(.easeInOut(duration: 0.25), value: chromeState.isVisible)
                            .accessibilityHidden(!chromeState.isVisible)
                            .disabled(showTVOptions || !chromeState.isVisible)
                        }
                    }
                    // D-pad scrub HUD: just the timeline band (in
                    // preview mode) while a chrome-hidden left/right
                    // scrub is in flight. Mutually exclusive with the
                    // full chrome above; never focusable, so it can't
                    // disturb the tile's focus hold.
                    .overlay(alignment: .bottom) {
                        if isSoleTile && !nowPlaying.isMinimized,
                           dpadScrub.active, !chromeState.isVisible {
                            DpadScrubHUD(store: store, scrub: dpadScrub)
                                .transition(.opacity)
                        }
                    }
                    #endif

                // tvOS N=1 chrome no longer lives here as an inline sibling
                // (which shrank the video). It is now a bottom .overlay on
                // gridArea above so the video stays full-bleed. See that
                // overlay for the focus-trap handling.

                // tvOS (Logan 2026-10-11): no bottom transport bar on the
                // N>=2 grid. Menu goes straight to the Leave Multiview
                // prompt and Add Channel lives in the tile long-press menu.
                // iPhone / iPad keep the bar.
                if !isSoleTile && Self.showsGridTransportBar {
                    // Transport bar spans edge-to-edge with its own
                    // black background, no outer horizontal padding so
                    // it reads as an integrated strip docked at the
                    // bottom, not a floating capsule. At N=1 on the
                    // unified path the PlaybackChromeOverlay's
                    // controls replace it; legacy users always see it.
                    //
                    // When the chrome is faded the transport bar
                    // collapses to height 0 (not just opacity 0) so
                    // the grid can expand into the freed space,
                    // previously this strip reserved ~80pt of
                    // permanent black at the bottom of the screen
                    // even while invisible, which the user flagged
                    // as wasted space.
                    MultiviewTransportBar(
                        store: store,
                        onAdd: { showAddSheet = true },
                        // Every platform: the X closes the SELECTED stream
                        // (the audio tile). Collapsing to the audio tile
                        // instead read as "it closed the wrong one"
                        // (Freyguy1975, Discord 2026-09-09) - it keeps
                        // exactly the tile the user just selected and
                        // removes the other one, the precise inverse of the
                        // intent, because Select on a tile takes audio. That
                        // fix landed on iPhone / iPad only; tvOS kept the
                        // collapse and the same report came back from the
                        // same tester on 1.8.34. The "Exit Multiview"
                        // collapse verb still lives on the Menu press, with
                        // its confirmation dialog.
                        //
                        // iPhone / iPad (Logan 2026-10-07): the red X closes
                        // Multiview completely; a single stream leaves from
                        // its tile's long-press menu. tvOS keeps the
                        // selected-stream close (Back exits there).
                        onExit: {
                            #if os(tvOS)
                            session.closeAudioTile()
                            #else
                            // 2026-10-12: at 2 or more tiles the X asks
                            // first (Back to Guide / Exit Multiview /
                            // Cancel), the same dialog Apple TV shows on
                            // Back. It used to call session.stop() here
                            // with no dialog. At one tile it exits directly.
                            if store.tiles.count >= 2 {
                                DebugLogger.shared.log(
                                    "[MV-Mode] X: exit dialog (tiles=\(store.tiles.count))",
                                    category: "Playback", level: .info)
                                if !showExitConfirmation {
                                    exitDialogSource = "X"
                                    showExitConfirmation = true
                                }
                            } else {
                                DebugLogger.shared.log(
                                    "[MV-Mode] X: close Multiview (tiles=\(store.tiles.count))",
                                    category: "Playback", level: .info)
                                #if os(iOS)
                                AppOrientationLock.release(reason: "Multiview X")
                                #endif
                                session.stop()
                            }
                            #endif
                        }
                    )
                    .frame(height: chromeState.isVisible ? nil : 0)
                    .opacity(chromeState.isVisible ? 1 : 0)
                    .clipped()
                    .allowsHitTesting(chromeState.isVisible)
                    .animation(.easeInOut(duration: 0.25), value: chromeState.isVisible)
                    // v1.6.12 (GH #11 follow-up): while the TVOptions
                    // panel is open, disable focus on the transport
                    // bar so D-pad-down past the last panel row has
                    // nowhere to escape, the panel's `.focusSection()`
                    // is just a preference; the focus engine still
                    // honors directional moves to other focusable
                    // views unless those views are .disabled. With
                    // this guard the panel becomes a true focus trap.
                    #if os(tvOS)
                    .disabled(showTVOptions || store.pendingStreamSwitchTileID != nil)
                    // Issue #31: the transport bar is its own focus
                    // section so D-pad-down from ANY tile (including a
                    // left-column one) lands on the right-aligned Add /
                    // Exit buttons. Without it tvOS does a geometric
                    // search that misses them from a left tile (the user
                    // had to arrow right first, then down). Mirrors the
                    // On Demand grid's `.focusSection()` (MoviesView),
                    // which makes Down land cleanly instead of by
                    // geometric jumps.
                    .focusSection()
                    #endif
                }
            }

            #if os(iOS)
            // Tap-to-dismiss (Logan 2026-08-26, phone parity with the
            // tvOS Back-hides-chrome rule): while chrome is up on a solo
            // session, a tap on the video / empty space hides it. This
            // clear catcher sits BETWEEN the tiles and the chrome, so
            // chrome buttons above it keep their taps; when chrome is
            // hidden it unmounts and the container's show-gesture (which
            // now only fires with chrome hidden) takes over.
            if chromeState.isVisible, !chromeState.isPinned, store.tiles.count == 1, !isHalfFolded {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture { chromeState.hideNow() }
            }
            #endif

            // N=1 chrome overlay, top bar (iOS) / bottom pill (tvOS).
            // Only mounted for unified-path users at N=1; legacy
            // users get a bare no-op mount (overlay renders nothing)
            // so `showAddSheet` / `chromeState` observers keep
            // working without introducing visible UI.
            // iOS: never mount the chrome inside the iPad mini. hideNow()
            // on minimize only started a fade, so the shrunken X, AirPlay,
            // "...", + and the engine badge flashed in the mini (Logan,
            // iPad 2026-10-11 21:24). The mini draws its own X in HomeView.
            if unifiedPath && !(isIOSMinimized) {
                PlaybackChromeOverlay(
                    store: store,
                    showAddSheet: $showAddSheet,
                    showTVOptions: $showTVOptions,
                    sleepTimerEnd: $sleepTimerEnd,
                    showStreamInfo: $showStreamInfo,
                    showRecordSheet: $showRecordSheet,
                    showSwitchStream: $showSwitchStream
                )
                // (No `.disabled(showTVOptions)` here, on tvOS this
                // overlay is empty by design; the actual chrome pills
                // live in `PlaybackBottomChrome_tvOS` rendered above
                // and that's where the focus-trap disable is wired.)
                #if os(iOS)
                // Half folded: the controls live in the panel under the
                // fold, so nothing overlays the video.
                .opacity(isHalfFolded ? 0 : 1)
                .allowsHitTesting(!isHalfFolded)
                .accessibilityHidden(isHalfFolded)
                #endif
            }

            #if os(iOS)
            if isHalfFolded, let g = halfFold.geometry {
                // Placed in the same frame the fold was measured in: the
                // panel starts right under the fold and runs to the bottom.
                VStack(spacing: 0) {
                    HalfFoldPlayerPanel(
                        store: store,
                        showAddSheet: $showAddSheet,
                        showTVOptions: $showTVOptions,
                        sleepTimerEnd: $sleepTimerEnd,
                        showStreamInfo: $showStreamInfo,
                        showRecordSheet: $showRecordSheet,
                        showSwitchStream: $showSwitchStream
                    )
                }
                .padding(.top, g.foldBottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            #endif

            #if os(tvOS)
            // Options panel at N=1 on the unified path. Reuses the
            // existing `TVPlayerOptionsPanel` from PlayerView; the
            // only difference is `onEnterMultiview: nil` so the
            // panel doesn't show an "Add Stream" row (our `+` pill
            // peer-sibling covers that). Bound to the audio tile's
            // `PlayerProgressStore` via `store.audioProgressStore`
            // the chrome overlay can reach back into whichever
            // tile currently holds audio through the registry we
            // added in Phase C.6a.
            //
            // Rendered above the grid but below the thermal /
            // relocate banners. Dismissal: tap an option (panel's
            // own `onDismiss`), Menu button (`.onExitCommand` on
            // the panel), or wait for the 5s chrome fade (we do
            // NOT hide it on fade, a panel open mid-fade would
            // blink; the Options panel has its own lifecycle).
            // v1.6.15.x diagnostic: the user reported a UI freeze if
            // they channel-flip via Siri Remote up/down then open
            // Options. The hypothesis is that
            // `PlayerSession.exit() + enterMultiview()` from
            // `flushPendingChannelChange` unmounts/remounts the
            // container fast enough that the new tile's
            // `registerProgressStore` (called from `.onAppear`)
            // hasn't fired by the time the user opens Options →
            // `audioProgressStore` is nil → panel doesn't mount →
            // chrome is pinned with no focusable target = "frozen".
            // Keep the diagnostic log so a future hardware test can
            // confirm or rule out the hypothesis.
            #if os(tvOS)
            // Extracted to a func: this interpolation inside the builder
            // closure blew the type-checker budget once the options panel
            // gained its version-switching arguments.
            let _ = logOptionsGateFailureIfNeeded()
            #endif
            if isSoleTile,
               showTVOptions,
               let audioStore = store.audioProgressStore,
               let audioTile = store.tiles.first {
                if streamPickerVisible,
                   let channelID = audioTile.item.dispatcharrChannelID,
                   let uuid = audioTile.item.uuid, !uuid.isEmpty {
                    // Switch Stream picker as the Options panel's SECOND
                    // PAGE. Rendered in the SAME slot as the options panel
                    // while `showTVOptions` stays true, so it inherits the
                    // panel's focus trap (tiles + bottom chrome are already
                    // `.disabled(showTVOptions)`) and touches NONE of the
                    // chrome focus/pin code. Closing it (Done, Menu, or a
                    // confirmed switch) sets showTVOptions=false, which
                    // restores chrome focus via the exact same proven path
                    // closing the options panel uses.
                    SwitchStreamView(
                        channelID: channelID,
                        channelUUID: uuid,
                        channelName: audioTile.item.name,
                        onClose: {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                streamPickerVisible = false
                                showTVOptions = false
                            }
                        },
                        initialStreamID: switchedStreamChannelUUID == uuid ? switchedStreamID : nil,
                        onSwitched: { id in
                            switchedStreamChannelUUID = uuid
                            switchedStreamID = id
                        },
                        onRowLiftedChange: { switchStreamRowLifted = $0 }
                    )
                    .id(audioTile.id)
                    // Hide the top-left ChannelInfoBanner while the
                    // picker is up; it otherwise covers the title.
                    .onAppear { nowPlaying.switchStreamIsVisible = true }
                    .onDisappear {
                        nowPlaying.switchStreamIsVisible = false
                        switchStreamRowLifted = false
                    }
                } else {
                    containerOptionsPanel(audioStore: audioStore)
                    // v1.6.12 (GH #11 follow-up): trap D-pad navigation
                    // inside the panel. Without `.focusSection()` tvOS
                    // lets focus escape down past the last row (Stream
                    // Info) into whatever's behind / below the panel,
                    // typically the chrome's Options pill, which left
                    // the panel still visible but unreachable. The
                    // matching pattern lives on PlayerView's panel
                    // instance; this brings the multiview path to
                    // parity. tvOS strongly prefers to keep focus inside
                    // a `focusSection`, so D-pad-down at the bottom of
                    // the scroll just stops there instead of leaping
                    // out.
                    .focusSection()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    // Audio tile id in the SwiftUI identity so switching
                    // audio tile (if that ever happens mid-panel) rebuilds
                    // the panel with fresh track lists.
                    .id(audioTile.id)
                    .onExitCommand {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showTVOptions = false
                        }
                    }
                }
            }

            #endif

            // v1.6.15.x: Stream Info overlay. Mounted when the user
            // toggles "Stream Info" inside the Options panel (tvOS)
            // or the iOS overflow menu. Reads from the audio tile's
            // `PlayerProgressStore` so the values reflect the
            // currently-audible stream regardless of which tile in a
            // multi-tile grid is active.
            //
            // Per-platform positioning matches the new
            // ChannelInfoBanner's dynamic-margin strategy:
            //   - tvOS: bottom-left, 40pt leading / 32pt bottom.
            //     Banner sits top-left so they're diagonally
            //     opposite, never overlapping. Back button dismisses
            //     (handled in `handleMenuPress`).
            //   - iPhone: top-leading, top inset reads the same
            //     dynamic safe-area calc the chrome bar uses, so the
            //     card slides in beneath the Dynamic Island /
            //     status bar instead of being clipped by it.
            //   - iPad / Mac: same dynamic top inset, but room to
            //     spare so we leave the card centered horizontally.
            // iOS gets a small close button on the card so the user
            // doesn't have to reopen the Options menu just to dismiss.
            if showStreamInfo, let audioStore = store.audioProgressStore {
                streamInfoOverlay(audioStore: audioStore)
                    .transition(.opacity)
            }

            if store.relocatingTileID != nil {
                relocateBanner
            }

            if store.isThermallyStressed {
                thermalBanner
            }

        }
        .environmentObject(chromeState)
        // NOTE: intentionally NO `onAppear { chromeState.reportInteraction() }`.
        // Under the new UX the container mounts with chrome hidden
        // (see `MultiviewChromeState.isVisible = false`). The user
        // sees just the stream on a fresh channel start and must
        // press Menu to summon the chrome. Auto-summoning on appear
        // made the first Menu press feel like a no-op because the
        // chrome was technically "visible" but not perceived yet, so
        // the press fell through to the minimize branch.
        //
        // v1.6.15: mirror this container's local chrome visibility
        // up to `NowPlayingManager.chromeIsVisible` so the
        // `ChannelInfoBanner` overlay (which lives in HomeView's
        // outer ZStack, not in this container's environment) can
        // lock its visibility to the same auto-fade timer. Cross-
        // platform, both iPhone/iPad (PlaybackChromeOverlay) and
        // tvOS (inline pills) read the same `chromeState`.
        // `initial: true` (#42): fire on mount too, so a freshly-mounted
        // container (cold launch / suspend-resume remount, where chromeState
        // re-inits to false) force-clears any `chromeIsVisible` left stranded
        // `true` by the previous mount. Without this the mirror only updates
        // on a *change*, so a stale `true` survives the remount and strands
        // the re-coupled ChannelInfoBanner, the v1.7.3 regression.
        .onChange(of: chromeState.isVisible, initial: true) { _, visible in
            nowPlaying.chromeIsVisible = visible
            debugLog("[MV-Chrome] chrome+info visible=\(visible) reason=\(chromeState.lastReason)")
        }
        // v1.6.15: wake chrome only on stream starts that explicitly
        // requested it (cold-launch auto-resume, channel-row tap).
        // Siri Remote up/down flips bump `streamStartedToken` but
        // NOT `chromeWakeToken`, so the channel-scroll path leaves
        // chrome hidden, that way a follow-up up/down keeps flipping
        // channels instead of landing on the chrome's Record pill.
        // The banner still appears on every flip via its own 5s
        // timer driven by `streamStartedToken`.
        // initial: true + consume: a fresh mount (cold launch, tune after a
        // full exit) is created IN the same transaction that publishes the
        // token, so a plain onChange never fires and the tune-in chrome
        // silently fails to appear until some other press summons it
        // (ATV field report 2026-08-13, 17 log-proven fresh tunes; a
        // guide re-tune "fixed" it because swap-from-mini observes from an
        // already-mounted container). Consuming the token keeps it a true
        // one-shot: without the nil-out, initial: true would replay a stale
        // wake on every later mount, including wakeChrome=false flips.
        .onChange(of: nowPlaying.chromeWakeToken, initial: true) { _, newToken in
            guard newToken != nil else { return }
            nowPlaying.chromeWakeToken = nil
            guard !nowPlaying.isMinimized else { return }
            chromeState.reportInteraction(reason: "channel change")
        }
        // Connection issue (2026-07-12, Android parity): when the sole live
        // tile's stream drops, summon + PIN the chrome so the Retry cell is
        // on screen for the whole outage, and land focus on it - a re-tune is
        // one Select away. Unpin on recovery; the normal 5s fade takes over.
        // tvOS-only behavior in effect: the pin + focus targets exist for the
        // sole-tile chrome, and phones use the tappable card instead.
        .onReceive(NotificationCenter.default.publisher(for: .connectionIssueChanged)) { note in
            #if os(tvOS)
            let active = (note.object as? Bool) ?? false
            // Soleness is read FRESH here (not the body-captured `isSoleTile`)
            // so a re-post from `MultiviewStore.remove`, fired after the tile
            // array already shrank to one, is evaluated against the current
            // count. That's how the become-sole-via-removal case summons the
            // outage chrome for the promoted tile (2026-07-13 review #162).
            let sole = PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1
            if active {
                guard sole else { return }
                summonConnectionIssueChrome()
            } else {
                // Release the connection-issue pin on recovery REGARDLESS of
                // tile count. The recovering tile may no longer be sole (the
                // user added a tile mid-outage), and the old isSoleTile guard
                // dropped that false-post, stranding the grid transport bar
                // permanently pinned-visible (2026-07-13 review #161).
                chromeState.setPinned(false, reason: .connectionIssue)
            }
            #endif
        }
        // v1.6.15.x: bridge `showStreamInfo` → audio tile's
        // `isStreamInfoVisible`. The audio tile's coordinator only
        // runs the volatile stats timer (codec, bitrate, sync,
        // drops) while this flag is true, keeping it off avoids
        // mpv lock contention when nothing is reading the values.
        // Without this bridge the StreamInfoCardView would render
        // with all-zeroes even after the user toggled it on, because
        // the toggle just flipped MultiviewContainerView's @State
        // and never reached the per-tile coordinator that owns the
        // timer. Same pattern PlayerView's legacy single-stream
        // path uses (PlayerView.swift onChange of showStreamInfo).
        .onChange(of: showStreamInfo) { _, visible in
            store.audioProgressStore?.isStreamInfoVisible = visible
            // v1.6.18: see the matching note in PlayerView.swift,
            // ChannelInfoBanner reads this flag to suppress itself
            // while Stream Info is open so the two overlays don't
            // overlap on iPhone.
            nowPlaying.streamInfoIsVisible = visible
        }
        #if os(tvOS)
        // Force focus onto the audio tile on mount.
        // `prefersDefaultFocus` is only a HINT, tvOS often ignores
        // it when the container mounts on top of an already-focused
        // view (the channel row the user just Select-pressed to
        // start playback). Without this explicit `@FocusState`
        // write, focus stays on that old channel row, Menu events
        // bypass the container's `.onExitCommand`, and the user has
        // to D-pad (which shifts focus into the container) before
        // Menu can summon chrome. The `Task.yield()` lets tvOS's own
        // focus pass complete first so our write lands last.
        .onAppear {
            // Arm the focus indicator's fade on entry. It starts visible
            // and only D-pad moves or interactions armed its timer, so a
            // grid entered from staging Play (chrome hidden, focus placed
            // programmatically) kept the ring, speaker icon, and name on
            // the audio tile forever (Apple TV 2026-11-05).
            chromeState.reportFocusActivity()
            Task { @MainActor in
                await Task.yield()
                if let audioID = store.audioTileID {
                    focusedTileID = audioID
                } else if let firstID = store.tiles.first?.id {
                    focusedTileID = firstID
                }
            }
        }
        // When the user minimizes to the corner, tvOS won't release
        // focus from the tile Button on its own, `.focusable(false)`
        // via the tile isn't honoured reliably for a focused view.
        // Post `.forceGuideFocus` so the guide (ChannelListView /
        // EPGGuideView) can programmatically take focus with its
        // own `@FocusState`. This is the only reliable way to move
        // focus off the container on tvOS.
        .onChange(of: nowPlaying.isMinimized) { _, minimized in
            if minimized {
                #if os(iOS)
                // The overlay is unmounted while minimized (see the
                // chrome mount above); hideNow() keeps the state tidy.
                // The iPad mini draws its own X (HomeView iOSMultiviewWrapper);
                // hide the full-screen chrome so an untappable shrunken copy
                // is not left in the mini.
                chromeState.hideNow()
                #endif
                // Clear local @FocusState so the binding no longer
                // pulls focus to the tile, then post the guide-focus
                // claim.
                focusedTileID = nil
                #if os(tvOS)
                // Opened from the in-place Search: Back lands on the
                // Search row that was opened, not the guide under it
                // (tvOS review 2026-11-05: the guide refocus stole it).
                if TVSearchOverlayState.shared.isUp {
                    DebugLogger.shared.log(
                        "[MV-Cmd] minimized over Search → restore opened row",
                        category: "Playback", level: .info
                    )
                    NotificationCenter.default.post(name: .aerioSearchRestoreFocus, object: nil)
                    return
                }
                #endif
                DebugLogger.shared.log(
                    "[MV-Cmd] minimized → forceGuideFocus",
                    category: "Playback", level: .info
                )
                NotificationCenter.default.post(name: .forceGuideFocus, object: nil)
            } else {
                #if os(iOS)
                // Expanding from the iPad mini: bring back the full-screen
                // controls that hideNow() took away on minimize.
                chromeState.reportInteraction(reason: "expand")
                #endif
                // v1.6.15: when the player un-minimizes, re-assert
                // focus on the front tile so the container's
                // `.onMoveCommand` (and its up/down channel-flip)
                // receives D-pad events immediately. Without this
                // focus stayed on the tab bar above (UITabBarButton),
                // and the user had to D-pad once just to "wake"
                // focus before any subsequent press did anything,
                // the "must press down first" symptom from internal
                // testing. The tiny `Task.yield()` lets tvOS's own
                // post-expand focus pass complete first so our
                // write lands last.
                if let firstID = store.tiles.first?.id {
                    Task { @MainActor in
                        await Task.yield()
                        focusedTileID = firstID
                    }
                }
            }
        }
        // v1.6.15: re-assert focus on the new front tile whenever
        // the tile id changes, covers the channel-flip path
        // (`changeChannel` → `PlayerSession.exit() + enterMultiview()`)
        // which clears tiles to a fresh id. Without this,
        // `focusedTileID` still pointed at the OLD id (now absent
        // from the focusable set), so the container sat in
        // "ambiguous focus" and dropped the next D-pad press.
        .onChange(of: store.tiles.first?.id) { _, newID in
            guard let newID, !nowPlaying.isMinimized else { return }
            Task { @MainActor in
                await Task.yield()
                focusedTileID = newID
            }
        }
        // v1.6.12 (GH #11 follow-up): pin chrome visibility while
        // the TVOptions panel is open so its 5s auto-fade timer
        // can't strand the panel on a faded background. On
        // dismiss we release the pin and report a fresh
        // interaction so the fade clock starts from "now" rather
        // than picking up where it left off.
        .onChange(of: showTVOptions) { _, showing in
            chromeState.setPinned(showing)
            if !showing {
                chromeState.reportInteraction()
                // Reset the Switch Stream sub-page so re-opening Options
                // shows the options list, not a stale picker. (The picker
                // lives INSIDE this panel presentation on tvOS, so closing
                // the panel closes it too, no separate chrome wiring.)
                streamPickerVisible = false
                // Panel dismissed with chrome still up: land focus back on
                // the Options pill. Without this the focus engine re-picks
                // the VIDEO TILE when the panel's focus section vanishes,
                // and visible chrome is then unreachable until it fades
                // and gets re-summoned (Logan, 2026-08-26: "select an
                // option, then wait for chrome to fade, press OK, reopen
                // Options"). Same three-step dance as the chrome-summon
                // fix above: release the tile's active hold, then claim
                // the pill on the NEXT runloop so the write lands after
                // the focus sections settle. The legacy PlayerView has
                // done the equivalent (tvFocus = .gearIcon) all along.
                dpadScrub.cancel()
                focusedTileID = nil
                Task { @MainActor in
                    await Task.yield()
                    if chromeState.isVisible && !showTVOptions {
                        focusedChrome = .options
                    }
                }
            }
        }
        #endif
        #if os(iOS)
        // iPad/iPhone: any tap anywhere in multiview reveals chrome +
        // resets the 5s fade timer. `.simultaneousGesture` so it
        // fires alongside the tile's own `.onTapGesture` (which
        // takes audio) rather than stealing it. Gated to chrome-HIDDEN:
        // with chrome up, the solo tap-catcher above owns the tap
        // (dismiss), and an unguarded report here would instantly
        // re-show what the catcher just hid.
        .simultaneousGesture(
            TapGesture().onEnded {
                if !chromeState.isVisible { chromeState.reportInteraction() }
            }
        )
        // v1.6.18: vertical swipe = channel flip (single-stream
        // live only). Gated on chrome being VISIBLE, the user
        // taps once to summon chrome, then swipes up/down to
        // flip channels. Each flip refreshes the chrome fade
        // timer so the Tap → Swipe → Swipe → Swipe flow keeps
        // working without re-tapping. Inverted from the tvOS
        // gate (which flips on chrome HIDDEN, since on tvOS
        // chrome-visible up/down navigates between Options /
        // Record / Add Stream pills), on iOS chrome doesn't
        // have D-pad navigable elements above the tile, so
        // gating on visible-chrome is the cleanest way to keep
        // accidental swipes during normal viewing from changing
        // the channel. `.simultaneousGesture` so the tile's own
        // tap-to-take-audio path still works (taps require
        // minimal movement; vertical swipes have lots, so the
        // tap recognizer won't fire). Direction matches tvOS:
        // up = next channel (+1), down = previous (-1).
        .simultaneousGesture(
            DragGesture(minimumDistance: 30)
                .onEnded { value in
                    guard chromeState.isVisible,
                          nowPlaying.isLive,
                          store.tiles.count == 1,
                          !nowPlaying.isMinimized,
                          // An In-Player edge slide owns its own drag.
                          !edgeAdjust.isEngaged else { return }
                    // The top strip belongs to the swipe-down PiP /
                    // minimize gesture below, never to a flip.
                    guard !PlayerTopStripSwipe.startsInStrip(
                        value.startLocation.y, height: containerHeight) else { return }
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    // Strong vertical bias: at least 40pt of
                    // vertical movement and at least 1.5×
                    // dominance over horizontal so iPad split-
                    // view drag-from-edge gestures don't get
                    // misread as channel flips.
                    guard abs(dy) > 40, abs(dy) > dx * 1.5 else { return }
                    let direction = dy < 0 ? +1 : -1
                    nowPlaying.changeChannel(direction: direction)
                    chromeState.reportInteraction()
                }
        )
        // Top-strip swipe down (Logan 2026-09-14): a downward drag that
        // STARTS in the close-button row pulls the player down; past the
        // threshold iPhone starts system PiP (docked-bar minimize when PiP
        // can't run) and iPad minimizes to the corner mini. Solo tile only:
        // PiP is a fullscreen affordance and the grid has no strip.
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .onChanged { value in
                    guard topStripSwipeEligible,
                          PlayerTopStripSwipe.startsInStrip(
                            value.startLocation.y, height: containerHeight) else { return }
                    topStripDragOffset = PlayerTopStripSwipe.followOffset(value.translation)
                }
                .onEnded { value in
                    guard topStripSwipeEligible,
                          PlayerTopStripSwipe.startsInStrip(
                            value.startLocation.y, height: containerHeight) else {
                        if topStripDragOffset != 0 { topStripDragOffset = 0 }
                        return
                    }
                    if PlayerTopStripSwipe.commits(value) {
                        performTopStripSwipeDown()
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                            topStripDragOffset = 0
                        }
                    }
                }
        )
        // In-Player Gestures (Settings → App Behaviors): edge slides for
        // brightness / volume. This is the host the iPhone actually shows
        // for a plain channel play (unified single-tile path), so the
        // slides have to live here as well as on the legacy chrome.
        .inPlayerEdgeGestures(
            isEnabled: store.tiles.count == 1 && !nowPlaying.isMinimized,
            host: "MultiviewContainerView"
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newValue in
            containerHeight = newValue
        }
        #endif
        #if os(tvOS)
        // tvOS: D-pad navigation only wakes the per-tile focus
        // indicator (accent ring + scale + shadow). The bottom
        // chrome (transport bar, Options/Add-Stream pills, scrubber)
        // stays hidden so the user can sweep focus between streams
        // without the UI sliding in every keystroke, per user
        // request, chrome is summoned exclusively by Menu/Back
        // (handled in `.onExitCommand` below).
        //
        // Button actions (Select press on a tile, pill tap, etc.)
        // still call `reportInteraction()`, they're the
        // "I intend to use the chrome" signal. Plain D-pad moves
        // are just "I'm looking around".
        .onMoveCommand { direction in handleTVMoveCommand(direction) }
        // Hold-to-scrub: move commands never autorepeat on a held
        // d-pad edge, so a window-level UIKit recognizer detects the
        // hold (0.4s) and a repeat task steps the shared scrub until
        // release. Enabled only for the sole-tile player with no
        // sheet/panel up; per-press eligibility (chrome hidden OR the
        // timeline band focused, scrubbable mode active) is checked in
        // startScrubHold, so short presses everywhere else and all
        // other holds pass through untouched.
        .background(
            ScrubHoldDetector(
                isEnabled: store.tiles.count == 1
                    && !nowPlaying.isMinimized
                    && !showAddSheet && !showTVOptions
                    && !showRecordSheet && !showExitConfirmation,
                onBegan: { dir in startScrubHold(dir) },
                onEnded: { stopScrubHold() }
            )
        )
        // Remote Control #195: mapped long-press slots on the bare player.
        // Up/Down holds (0.25s, under the 300ms flip debounce) and Select
        // hold (0.35s). Left/Right holds stay with ScrubHoldDetector, whose
        // ineligible path dispatches leftLong/rightLong (startScrubHold).
        .background(
            PlayerLongPressDetector(
                isEnabled: barePlayerState,
                onBegan: { type in handlePlayerLongPress(type) }
            )
        )
        .onChange(of: chromeState.isVisible) { _, visible in
            // N>=2 grid has no tvOS chrome to focus (Logan 2026-10-11): a
            // tile Select still bumps the chrome clock, but focus must stay
            // on the tile instead of being released to a pill that is gone.
            if visible && store.tiles.count >= 2 { return }
            if visible {
                // v1.7.x: when chrome appears, programmatically move
                // focus to the "+" / Add Stream pill so the user can
                // build out a multiview tile pile with a single
                // Menu/Back-then-Select sequence regardless of which
                // tile was previously focused.
                //
                // LONG-STANDING BUG FIX (tvOS 26 + 27, many user reports):
                // "press Menu, chrome appears but the pills won't focus;
                // summon twice and it works." ROOT CAUSE (10-agent sweep,
                // unanimous): the video tile is an ACTIVELY-held focus owner
                // that is never released on summon, it is `.disabled` only
                // by `showTVOptions` (NOT by chrome visibility), its
                // `focusedTileID` stays pinned to it (only cleared on
                // minimize), and it keeps `.prefersDefaultFocus`. A bare
                // `focusedChrome` write cannot pull focus off an actively
                // held tile that sits in a sibling focus region, which is
                // exactly why simply re-asserting `focusedChrome` (even in a
                // retry loop) never worked. So:
                //   1. RELEASE the tile's hold (focusedTileID = nil) so the
                //      engine must re-resolve focus, and
                //   2. the tile's `.prefersDefaultFocus` is gated off while
                //      chrome is visible (see the tile modifier) so the
                //      engine does NOT re-pick the tile, and
                //   3. claim the pill on the NEXT runloop (Task.yield) so the
                //      write lands AFTER the pills' `.disabled(false)`
                //      realizes, the same deferral every other focus write
                //      in this file uses (onAppear seed, relocate reassert).
                // Summoning chrome supersedes any in-flight D-pad
                // scrub: drop it uncommitted (Menu = "never mind").
                dpadScrub.cancel()
                focusedTileID = nil
                Task { @MainActor in
                    await Task.yield()
                    // Re-check: the user may have dismissed chrome or opened
                    // the Options panel during the hop.
                    if chromeState.isVisible && !showTVOptions {
                        // Connection issue: the Retry cell leads the row and
                        // is the action the user wants, so land there.
                        // Otherwise default focus is the Pause cell, the
                        // row's screen-centered anchor (Logan 2026-09-11).
                        // Pause ALWAYS renders now (the transport cells only
                        // dim without a window), so do not gate on a
                        // scrubbable window: at tune-in Live Rewind is not
                        // buffering yet, and the old gate sent the FIRST
                        // chrome showing to Add Stream / Multiview (ATV
                        // trace 2026-09-14) while later showings hit Pause.
                        focusedChrome = if store.audioProgressStore?.connectionIssueActive == true {
                            .retry
                        } else {
                            .playPause
                        }
                    }
                }
            } else {
                // When chrome fades, release any pill focus AND restore the
                // tile as the explicit focus holder. `.prefersDefaultFocus`
                // is hint-only / unreliable (the whole reason this file
                // drives `focusedTileID` directly), so we must re-pin it or
                // D-pad + the up/down channel-flip would be dropped until the
                // user nudges focus.
                focusedChrome = nil
                if !nowPlaying.isMinimized, let id = store.tiles.first?.id {
                    focusedTileID = id
                }
            }
        }
        #endif
        .onChange(of: showAddSheet) { _, presenting in
            // Flip `isPickerPresented` whenever the add-sheet opens
            // or closes. Every tile's `MultiviewTileView.shouldPause`
            // reads this and pauses its mpv handle, stops live
            // decode while the picker's channel list is rendering
            // so we don't OOM at 1.8+ GB RSS on Apple TV 4K.
            // Resumes on dismissal.
            store.isPickerPresented = presenting
            // A presented cover must PAUSE the fade, not race it: the
            // chrome kept counting down behind the picker and was gone
            // when the user came back (Logan 2026-09-11).
            chromeState.setPinned(presenting)
            if !presenting { chromeState.reportInteraction() }
        }
        .task(watchThermalState)
        // jonzey231/AerioTV-Android#148: a paused solo player showed a frozen
        // frame with no controls, and the auto-hide ran regardless. Any pause
        // (chrome button, Play/Pause, Select, a media key, the lock screen)
        // flips the tile's isPaused, so read it from the progress store:
        // pause shows the chrome and holds it, resume restarts the countdown.
        .task(id: store.audioProgressStoreRevision) {
            guard let ps = store.audioProgressStore else {
                chromeState.setPausedHold(false)
                return
            }
            for await paused in ps.$isPaused.removeDuplicates().values {
                chromeState.setPausedHold(paused && store.tiles.count == 1)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .multiviewRequestOpenAddSheet)
        ) { _ in
            // ⌘N keyboard shortcut (or any future programmatic
            // request) asks us to open the add-sheet.
            showAddSheet = true
        }
        #if os(tvOS)
        // Menu-button stack for multiview (innermost → outermost):
        //   1. Add-sheet present  → dismiss sheet (handled by sheet)
        //   2. Relocate mode      → dismiss relocate (tile .onExitCommand)
        //   3. Fullscreen tile    → collapse back to grid
        //   4. Multiview active   → exit multiview (calls session.exit)
        //
        // Without this, Menu inside the grid falls past multiview to
        // HomeView / the tab bar, which feels like the app is
        // ejecting the user instead of leaving multiview. SwiftUI's
        // `.onExitCommand` on a non-focused container is best-effort
        // but in practice works because the `.focusSection()` at the
        // grid scope gives us ownership of d-pad + Menu within that
        // region.
        .onExitCommand { handleTVExitCommand() }
        // GH #11 fix: also listen for the .playerBackPress relay so
        // MainTabView's outer `.onExitCommand` (which fires after the
        // user expands from mini back to fullscreen via Play/Pause,
        // focus is still on the guide cell, so the container's own
        // .onExitCommand doesn't fire) routes through the same
        // chrome-cycle logic. Without this, post-expand Back goes
        // directly to `nowPlaying.minimize()` and skips the
        // chrome-reveal step the user expects.
        .onReceive(NotificationCenter.default.publisher(for: .playerBackPress)) { _ in
            handleMenuPress(source: "playerBackPress")
        }
        .onPlayPauseCommand { handleTVPlayPauseCommand() }
        // Remote Control #195: host the player's Left-press overlays.
        // ZStack overlay (not a cover) so the live picture stays
        // underneath; each overlay owns its focus + Back, and
        // `barePlayerState` going false suppresses the container-level
        // press handling while one is up.
        .overlay {
            if showChannelsOverlay {
                ChannelListOverlay(
                    channels: ChannelStore.shared.channels,
                    activeGroupToken: playerOverlayGroupSeed,
                    allGroups: ChannelStore.shared.orderedGroups,
                    onTune: { item in
                        withAnimation(.easeInOut(duration: 0.2)) { showChannelsOverlay = false }
                        nowPlaying.tuneDirect(item)
                    },
                    onDismiss: {
                        withAnimation(.easeInOut(duration: 0.2)) { showChannelsOverlay = false }
                    }
                )
                .transition(.opacity)
            }
            if showRecentsOverlay {
                RecentChannelsOverlay(
                    onTune: { item in
                        withAnimation(.easeInOut(duration: 0.2)) { showRecentsOverlay = false }
                        nowPlaying.tuneDirect(item)
                    },
                    onDismiss: {
                        withAnimation(.easeInOut(duration: 0.2)) { showRecentsOverlay = false }
                    }
                )
                .transition(.opacity)
            }
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showAddSheet) {
            // The real channel picker: Favorites / Recent / All
            // Channels, routed through `MultiviewStore.add(...)`.
            AddToMultiviewSheet(isPresented: $showAddSheet)
                .presentationDetents([.fraction(0.45), .large])
                .presentationDragIndicator(.visible)
        }
        // Swap Stream: the SAME picker, targeted at one existing tile.
        // Driven by the store so the per-tile menu (which lives deep in
        // the tile view) can raise it without threading a binding down.
        .sheet(isPresented: swapSheetBinding) {
            AddToMultiviewSheet(
                isPresented: swapSheetBinding,
                swapTargetTileID: store.pendingSwapTileID
            )
            .presentationDetents([.fraction(0.45), .large])
            .presentationDragIndicator(.visible)
        }
        #else
        // tvOS: use `fullScreenCover` instead of `.sheet`. SwiftUI's
        // default sheet on tvOS renders as a small centred modal
        // sized like an iPad form sheet, which truncates the
        // "Add to Multiview" title and crams the channel rows into
        // an unreadable column. Full-screen gives us the whole
        // display to work with and matches how the tvOS system
        // itself surfaces pickers (Settings sheets, AirPlay picker).
        .fullScreenCover(isPresented: $showAddSheet) {
            AddToMultiviewSheet(isPresented: $showAddSheet)
        }
        // Swap Stream: same picker, same full-screen treatment, aimed at
        // the tile the user long-pressed.
        .fullScreenCover(isPresented: swapSheetBinding) {
            AddToMultiviewSheet(
                isPresented: swapSheetBinding,
                swapTargetTileID: store.pendingSwapTileID
            )
        }
        #endif
        // Record sheet, presented by the Record pill in the tvOS
        // bottom chrome or the iOS top chrome's record button.
        // Populated from the audio tile's currently-playing program
        // via `ChannelDisplayItem`'s EPG fields. Closure-safe: if
        // the audio tile has gone away (user removed the last tile
        // between opening the sheet and it rendering), we render
        // an EmptyView so SwiftUI dismisses the sheet cleanly.
        #if os(iOS)
        .sheet(isPresented: $showRecordSheet) {
            recordSheetContent
        }
        #else
        .sheet(isPresented: $showRecordSheet) {
            recordSheetContent
        }
        #endif
        // Switch Stream picker. iOS presents it as a sheet. tvOS does NOT
        // use a third .fullScreenCover (stacking a third cover breaks the
        // tvOS 27 focus engine, the unpresented cover steals focus from
        // the bottom chrome). tvOS instead renders it as an inline overlay
        // in the gridArea ZStack above, the same pattern as the Options
        // panel.
        #if os(iOS)
        .sheet(isPresented: $showSwitchStream) {
            switchStreamSheetContent
        }
        // Per-tile Switch Stream (tile long-press menu, 2026-08-28).
        .sheet(isPresented: Binding(
            get: { store.pendingStreamSwitchTileID != nil },
            set: { if !$0 { store.pendingStreamSwitchTileID = nil } }
        )) {
            if let switchID = store.pendingStreamSwitchTileID,
               let switchTile = store.tiles.first(where: { $0.id == switchID }),
               let switchChannelID = switchTile.item.dispatcharrChannelID,
               let switchUUID = switchTile.item.uuid, !switchUUID.isEmpty {
                SwitchStreamView(
                    channelID: switchChannelID,
                    channelUUID: switchUUID,
                    channelName: switchTile.item.name,
                    onClose: { store.pendingStreamSwitchTileID = nil }
                )
            } else {
                EmptyView()
            }
        }
        #endif
        // Tile context menu's Add Channel: the menu can't reach
        // showAddSheet directly (it lives deep in the tile view), so it
        // raises a store flag. Small delay lets the system menu finish
        // dismissing before the sheet presents.
        .modifier(AddSheetRequestBridge(store: store, showAddSheet: $showAddSheet))
        #if os(tvOS)
        // Per-tile Switch Stream as a NATIVE dialog (Logan 2026-08-28:
        // the custom picker was a visual break in the tile flow). The
        // battle-tested switch machinery lives in SwitchStreamFlow
        // (change_stream + confirm-by-status-url + reprime).
        .onChange(of: store.pendingStreamSwitchTileID) { _, newID in
            guard let id = newID,
                  let tile = store.tiles.first(where: { $0.id == id }),
                  let chID = tile.item.dispatcharrChannelID,
                  let uuid = tile.item.uuid, !uuid.isEmpty else { return }
            switchDialogChannelName = tile.item.name
            switchDialogUUID = uuid
            Task { @MainActor in
                // Fresh user level before opening, same as the player:
                // a denial shows the plain message instead of the list.
                guard await SwitchStreamFlow.recheckAdmin(
                    server: ChannelStore.shared.activeServer,
                    trigger: "Switch Stream open") else {
                    debugLog("[SwitchStream] multiview: account is not a Dispatcharr admin on a fresh read; not listing streams")
                    store.pendingStreamSwitchTileID = nil
                    switchDialogErrorMessage = SwitchStreamFlow.switchDeniedMessage
                    switchDialogError = true
                    return
                }
                switchDialogOptions = await SwitchStreamFlow.loadOptions(
                    server: ChannelStore.shared.activeServer,
                    channelID: chID, channelUUID: uuid) ?? []
                switchDialogVisible = true
            }
        }
        .confirmationDialog(
            switchDialogChannelName,
            isPresented: $switchDialogVisible,
            titleVisibility: .visible
        ) {
            ForEach(switchDialogOptions) { option in
                Button(option.isCurrent ? "\(option.title)  (Current)" : option.title) {
                    let uuid = switchDialogUUID
                    store.pendingStreamSwitchTileID = nil
                    Task { @MainActor in
                        if let message = await SwitchStreamFlow.performSwitch(
                            server: ChannelStore.shared.activeServer,
                            channelUUID: uuid, streamID: option.id) {
                            switchDialogErrorMessage = message
                            switchDialogError = true
                        }
                    }
                }
            }
        } message: {
            Text(switchDialogOptions.isEmpty
                 ? "No alternate streams are available for this channel."
                 : "Pick the provider stream for this channel. Playback continues without interruption.")
        }
        .onChange(of: switchDialogVisible) { _, visible in
            // Dialog dismissed without a pick: clear the pending target
            // so the same tile can raise it again.
            if !visible { store.pendingStreamSwitchTileID = nil }
        }
        .alert("Stream Not Switched", isPresented: $switchDialogError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(switchDialogErrorMessage)
        }
        #endif
        // Exit-confirmation dialog. Presented when the user presses
        // Menu/Back with chrome already visible (see the `onExitCommand`
        // comment above for the full Menu stack). Confirming runs
        // the appropriate exit action for the current tile count;
        // cancelling dismisses with no state change. On tvOS the
        // Menu button dismisses the dialog without confirming (SwiftUI
        // built-in), and `reportInteraction()` keeps chrome alive
        // while the dialog is visible so the user isn't stranded
        // staring at faded chrome after they cancel.
        .confirmationDialog(
            exitConfirmationTitle,
            isPresented: $showExitConfirmation,
            titleVisibility: .visible
        ) {
            // "Back to Guide" (2026-10-12, Android parity): the Multiview
            // keeps playing in the background with its channels staged;
            // the guide's long-press menu adds and removes tiles in place
            // and the banner above the guide returns to it. Listed first.
            // (The 2026-08-31 "Back to TV Guide" tore the players down and
            // re-armed staging; this one keeps them running.)
            if MultiviewBackgroundSession.canEnter {
                Button("Back to Guide") {
                    exitDialogDismissReason = "action: Back to Guide"
                    DebugLogger.shared.log(
                        "[MV-Cmd] exit dialog: Back to Guide (tiles=\(store.tiles.count))",
                        category: "Playback", level: .info)
                    MultiviewBackgroundSession.shared.enter()
                }
            }
            Button(exitConfirmationPrimary, role: .destructive) {
                exitDialogDismissReason = "action: \(exitConfirmationPrimary)"
                performConfirmedExit()
            }
            #if os(iOS)
            // iOS presents a confirmationDialog as a popover anchored to
            // its source (iPad always; iPhone on iOS 26 and later), and
            // UIKit hides the .cancel action in a popover: tapping outside
            // is the cancel. Logan 2026-10-12: Cancel must be visible as
            // on Apple TV, so iOS lists it as a plain action (no role).
            Button("Cancel") {
                exitDialogDismissReason = "cancel"
                chromeState.reportInteraction()
            }
            #else
            Button("Cancel", role: .cancel) {
                exitDialogDismissReason = "cancel"
                // Keep chrome alive so the user isn't left staring
                // at faded pills after they back out.
                chromeState.reportInteraction()
            }
            #endif
        } message: {
            Text(exitConfirmationMessage)
        }
        // Theme accent for the dialog buttons, as the guide's menus get
        // from the tab view: the container mounts outside it, so the
        // Leave Multiview prompt drew in plain system styling (tvOS
        // review 2026-11-05).
        .tint(Color.accentPrimary)
        .onChange(of: showExitConfirmation) { _, shown in
            if shown {
                DebugLogger.shared.log("[MV-Cmd] exit dialog presented (source=\(exitDialogSource))",
                                       category: "Playback", level: .info)
            } else {
                DebugLogger.shared.log("[MV-Cmd] exit dialog dismissed (\(exitDialogDismissReason ?? "menu"))",
                                       category: "Playback", level: .info)
                exitDialogDismissReason = nil
            }
        }
    }

    /// Title for the exit-confirmation dialog. Phrased per tile
    /// count so "Exit multiview?" at N=1 doesn't read as nonsensical
    /// (there's nothing "multi" to exit).
    private var exitConfirmationTitle: String {
        if PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1 {
            return "Exit Playback?"
        }
        return "Leave Multiview?"
    }

    /// Primary-button label for the exit-confirmation dialog. Short
    /// imperative verb matching the title's phrasing.
    /// iOS only: the container sits inside the iPad docked mini. The
    /// chrome overlay is not mounted in that state.
    private var isIOSMinimized: Bool {
        #if os(iOS)
        return nowPlaying.isMinimized
        #else
        return false
        #endif
    }

    #if os(iOS)
    /// iPhone Duo half folded with a horizontal fold, under the full-screen
    /// single player only (not Multiview, not the mini player).
    private var isHalfFolded: Bool {
        halfFold.geometry != nil
            && PlaybackFeatureFlags.useUnifiedPlayback
            && store.tiles.count == 1
            && !nowPlaying.isMinimized
    }

    /// Space under the fold the video stays out of while half folded.
    private var halfFoldVideoBottomInset: CGFloat {
        guard isHalfFolded, let g = halfFold.geometry else { return 0 }
        return max(0, g.height - g.foldTop)
    }
    #endif

    private var exitConfirmationPrimary: String {
        if PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1 {
            return "Exit"
        }
        return "Exit Multiview"
    }

    /// Content for the Record sheet. Resolves the audio tile and
    /// its `ChannelDisplayItem` at render time so the sheet always
    /// reflects the current audio tile, if the user changed audio
    /// focus between tapping Record and the sheet animating in,
    /// they see the latest channel's program, not a stale snapshot.
    /// Renders `EmptyView` only when there's no audio tile or no
    /// stream URL on it, both are unreachable in practice because
    /// the parent `canRecordCurrentProgram*` gate already requires
    /// a stream URL. v1.6.8 (B1 Phase 1): no longer falls through
    /// to `EmptyView` when EPG metadata is missing, Dispatcharr
    /// playlists routinely have no `currentProgram` populated, and
    /// the prior gate left users on those playlists with an
    /// invisible / empty record sheet. The fallback path uses
    /// generic title + a 60-minute default duration that the user
    /// can override via `RecordProgramSheet`'s pre/post-roll
    /// controls.
    @ViewBuilder
    private var recordSheetContent: some View {
        // Hold the chrome up for as long as the Record cover is on
        // screen; released (and re-armed) on dismissal. Attached to the
        // sheet CONTENT rather than as another onChange on the container,
        // whose modifier chain is already at the type-checker budget.
        recordSheetBody
            .onAppear { chromeState.setPinned(true) }
            .onDisappear {
                chromeState.setPinned(false)
                chromeState.reportInteraction()
            }
    }

    @ViewBuilder
    private var recordSheetBody: some View {
        if let audioID = store.audioTileID,
           let audio = store.tiles.first(where: { $0.id == audioID }),
           audio.item.streamURL != nil {
            let now = Date()
            // Title fallback: prefer the EPG-known program name,
            // otherwise the generic "<channel> live recording" so the
            // sheet has something readable when Dispatcharr playlists
            // don't have `currentProgram` populated yet.
            let programTitle: String = audio.item.currentProgram
                ?? "\(audio.item.name) live recording"
            let start: Date = audio.item.currentProgramStart ?? now
            let end: Date = (audio.item.currentProgramEnd
                .flatMap { $0 > now ? $0 : nil })
                ?? now.addingTimeInterval(3600)
            RecordProgramSheet(
                programTitle: programTitle,
                // `RecordProgramSheet.programDescription` is a
                // non-optional `String`; `ChannelDisplayItem` stores
                // it as `String?`. Fall back to an empty string
                // when EPG didn't provide a description (common for
                // short/news programs), the sheet renders an empty
                // description area cleanly.
                programDescription: audio.item.currentProgramDescription ?? "",
                channelID: audio.item.id,
                channelName: audio.item.name,
                scheduledStart: start,
                scheduledEnd: end,
                // The chrome's Record pill is only enabled when the
                // user is actively watching, so the recording is
                // always "from now", `isLive: true` drives the
                // "Record from Now" wording + the current-time seek.
                // `hasEPG` only affects the title fallback above
                // (use the program name when known, otherwise the
                // generic "<channel> live recording" string).
                isLive: true,
                dispatcharrChannelID: audio.item.dispatcharrChannelID,
                streamURL: audio.item.streamURL,
                channelLogoURL: audio.item.logoURL
            )
        } else {
            EmptyView()
        }
    }

    #if os(iOS)
    /// iOS sheet content for the Switch Stream picker. (tvOS presents the
    /// picker as a page inside the Options panel, see the panel block.)
    /// Resolves the audio tile's Dispatcharr ids at render time; EmptyView
    /// if absent so the sheet dismisses cleanly.
    @ViewBuilder
    private var switchStreamSheetContent: some View {
        if let audioID = store.audioTileID,
           let audio = store.tiles.first(where: { $0.id == audioID }),
           let channelID = audio.item.dispatcharrChannelID,
           let uuid = audio.item.uuid, !uuid.isEmpty {
            SwitchStreamView(
                channelID: channelID,
                channelUUID: uuid,
                channelName: audio.item.name,
                onClose: { showSwitchStream = false },
                // Persisted in-session selection for THIS channel, so a
                // re-open shows the switched stream rather than the stale
                // /status.stream_id.
                initialStreamID: switchedStreamChannelUUID == uuid ? switchedStreamID : nil,
                onSwitched: { id in
                    switchedStreamChannelUUID = uuid
                    switchedStreamID = id
                }
            )
        } else {
            let _ = logEmptySwitchSheet()
            EmptyView()
        }
    }

    /// Diagnostic: the sheet was asked for but the audio tile has no
    /// Dispatcharr identity, so it renders empty. Says which piece is missing.
    private func logEmptySwitchSheet() {
        let audio = store.audioTileID.flatMap { id in store.tiles.first(where: { $0.id == id }) }
        debugLog("[SwitchStream] sheet EMPTY: audioTileID=\(store.audioTileID ?? "nil") tileFound=\(audio != nil) "
                 + "channelPK=\(audio?.item.dispatcharrChannelID.map(String.init) ?? "nil") "
                 + "hasUUID=\(!(audio?.item.uuid ?? "").isEmpty) tiles=\(store.tiles.count)")
    }
    #endif

    #if os(tvOS)
    /// Whether the audio tile's channel can Switch Stream: a Dispatcharr
    /// channel (int pk + proxy uuid) on a Direct Connect admin server.
    /// Gates the tvOS Options panel's "Switch Stream" row. The iOS path
    /// has its own copy in `PlaybackChromeOverlay`.
    /// Switch Version context for a solo VOD tile (container parity
    /// with the legacy cover's panel; Logan's ask 2026-08-25). Empty
    /// everywhere else so the panel hides the section.
    private var vodPanelVersionOptions: [VODVersionOption] {
        store.vodSoloTile != nil ? store.vodVersionOptions : []
    }

    private func logOptionsGateFailureIfNeeded() {
        if showTVOptions, store.audioProgressStore == nil {
            let tileID = store.audioTileID ?? "nil"
            let firstID = store.tiles.first?.id ?? "nil"
            debugLog("[MV-Cmd] OPTIONS PANEL gate failed: showTVOptions=true but audioProgressStore=nil (audioTileID=\(tileID) tiles=\(store.tiles.count) firstTileID=\(firstID))")
        }
    }

    /// The options panel construction, extracted whole: inline in the
    /// container body its argument list blew the type-checker budget
    /// once version switching joined it.
    private func containerOptionsPanel(audioStore: PlayerProgressStore) -> some View {
        // The store is a plain local here, not an observed object, so a
        // Video Scale selection used to change `aspectMode` without ever
        // re-rendering this panel: the pill highlight never moved. The
        // bridge below observes the store so the selection sticks.
        ObservingProgressStore(store: audioStore) { audioStore in
        TVPlayerOptionsPanel(
                        audioTracks: audioStore.audioTracks,
                        currentAudioTrackID: audioStore.currentAudioTrackID,
                        subtitleTracks: audioStore.subtitleTracks,
                        currentSubtitleTrackID: audioStore.currentSubtitleTrackID,
                        speed: audioStore.speed,
                        // A solo VOD tile (beginVOD) is the one non-live
                        // container session; everything else stays live.
                        isLive: store.vodSoloTile == nil && store.catchupTile == nil,
                        sleepTimerEnd: $sleepTimerEnd,
                        showStreamInfo: $showStreamInfo,
                        setAudioTrack: { audioStore.setAudioTrackAction?($0) },
                        setSubtitleTrack: { audioStore.setSubtitleTrackAction?($0) },
                        setSpeed: { audioStore.setSpeedAction?($0) },
                        onDismiss: {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showTVOptions = false
                            }
                        },
                        // Deliberately nil, `+` pill is a peer action
                        // in `PlaybackChromeOverlay`. Listing "Add Stream"
                        // inside this panel would be a second path to
                        // the same action, which is the workflow the
                        // user explicitly asked us to remove.
                        onEnterMultiview: nil,
                        // Switch Stream, only for an admin Dispatcharr
                        // channel with a pk + uuid. Flips to the picker
                        // PAGE in this same panel (no separate overlay).
                        onSwitchStream: canSwitchStreamForAudioTile ? {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                streamPickerVisible = true
                            }
                        } : nil,
                        onRadioMode: RadioModeSession.canEnterFromPlayer
                            ? { RadioModeSession.shared.enterFromPlayer() } : nil,
                        // Issue #48: live layout picker for the current tile
                        // count. Selecting a mode persists it and the grid
                        // reflows underneath while the panel stays open.
                        // Switch Version for a solo VOD tile (container
                        // parity with the legacy cover's panel).
                        versionOptions: vodPanelVersionOptions,
                        currentVersionOptionID: store.vodCurrentVersionID,
                        onSelectVersion: vodSelectVersionHandler,
                        layoutOptions: MultiviewLayoutMode.available(forTileCount: store.tiles.count),
                        currentLayout: layoutMode,
                        onSelectLayout: { mode in
                            withAnimation(.easeInOut(duration: 0.2)) { layoutMode = mode }
                        },
                        // Video Scale is a solo-player affordance: with
                        // 2+ tiles the grid stays Fit, so the section
                        // hides itself.
                        videoScaleMode: audioStore.aspectMode,
                        onSelectVideoScale: store.tiles.count <= 1
                            ? { audioStore.setVideoScale($0) }
                            : nil
                    )
        }
    }

    private var vodSelectVersionHandler: ((VODVersionOption) -> Void)? {
        guard !vodPanelVersionOptions.isEmpty else { return nil }
        return { option in
            withAnimation(.easeInOut(duration: 0.15)) { showTVOptions = false }
            store.switchVODVersion(option)
        }
    }

    private var canSwitchStreamForAudioTile: Bool {
        guard let audioID = store.audioTileID,
              let audio = store.tiles.first(where: { $0.id == audioID }),
              audio.item.dispatcharrChannelID != nil,
              let uuid = audio.item.uuid, !uuid.isEmpty
        else { return false }
        return ChannelStore.shared.activeServer?.dispatcharrCanSwitchStream ?? false
    }
    #endif

    /// Body text for the exit-confirmation dialog. Explains what
    /// happens after tapping the primary button so the user isn't
    /// surprised by the destination view.
    private var exitConfirmationMessage: String {
        if PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1 {
            return "Stops playback and returns to the channel guide."
        }
        return "Exit Multiview stops every channel and returns to the guide."
    }

    /// Run the actual exit action that the confirmation dialog was
    /// guarding. Separated from the `onExitCommand` closure so the
    /// confirmation's Yes-button and any future programmatic exit
    /// path (e.g. iPad toolbar "Exit" button) share one code path.
    private func performConfirmedExit() {
        // Exit Multiview stops every channel and returns to the guide
        // (Logan 2026-10-11, parity with Android, where Exit Multiview
        // clears the store). It used to collapse N>=2 to the audio tile,
        // which left a one-tile Multiview playing full screen.
        #if os(iOS)
        AppOrientationLock.release(reason: "Exit Multiview")
        #endif
        session.stop()
    }

    #if os(tvOS)
    /// Summon + pin the sole-tile chrome for a live connection issue and land
    /// focus on the Retry cell, so a re-tune is one Select away for the whole
    /// outage. Shared by the `.connectionIssueChanged` notification handler and
    /// the become-sole `.onChange(of: tiles.count)` path so both raise the
    /// identical outage chrome (2026-07-13 review).
    #if os(tvOS)
    /// Remote Control #195: true when the sole live tile owns the D-pad
    /// (mirror of Android's dpadVerticalCaptured model). Mapped short-press
    /// actions apply ONLY on the bare fullscreen live player: any chrome,
    /// sheet, overlay, scrub HUD, replay, or the mini state hands the
    /// presses back to normal focus traversal.
    private var barePlayerState: Bool {
        store.tiles.count == 1
            && store.catchupTile == nil
            && !nowPlaying.isMinimized
            && !chromeState.isVisible
            && !dpadScrub.active
            && !playerOverlayOpen
            && !showAddSheet && !showTVOptions
            && !showRecordSheet && !showExitConfirmation
    }

    /// Group seed for the Channels overlay: the watched channel's own group
    /// (falls back to All). Overlay-local from there - browsing never
    /// re-filters the guide behind the player.
    private var playerOverlayGroupSeed: String {
        if let group = nowPlaying.playingItem?.group, !group.isEmpty {
            return group
        }
        return "All"
    }

    /// Remote Control #195: the centralized PlayerRemoteAction dispatcher.
    /// Returns false for actions this surface can't run (the caller then
    /// falls through to the legacy handling / focus wake).
    @discardableResult
    private func executePlayerAction(_ action: PlayerRemoteAction) -> Bool {
        // A VOD session has no channels: the channel-flavored actions
        // (flip, last, Channels/Recents overlays - D-pad Left's default)
        // fall through to the plain focus/chrome wake instead of
        // surfacing live-TV surfaces over a movie (Logan 2026-08-26).
        let isVODSession = store.vodSoloTile != nil
        switch action {
        case .channelUp:
            guard !isVODSession else { return false }
            nowPlaying.changeChannel(direction: +1)
            return true
        case .channelDown:
            guard !isVODSession else { return false }
            nowPlaying.changeChannel(direction: -1)
            return true
        case .lastChannel:
            guard !isVODSession else { return false }
            nowPlaying.zapToPreviousChannel()
            return true
        case .channelList:
            guard !isVODSession else { return false }
            withAnimation(.easeInOut(duration: 0.2)) { showChannelsOverlay = true }
            return true
        case .recentChannels:
            guard !isVODSession else { return false }
            withAnimation(.easeInOut(duration: 0.2)) { showRecentsOverlay = true }
            return true
        case .toggleControls:
            chromeState.reportInteraction()
            return true
        case .showProgramInfo:
            // Re-arm the tune-in banner (channel info card + hint chips).
            nowPlaying.streamStartedToken = UUID()
            return true
        case .optionsMenu:
            showTVOptions = true
            return true
        case .minimizeToGuide:
            if isVODSession {
                // No corner-mini for VOD: the mapped gesture exits with
                // the position saved, same as Back.
                store.saveVODProgressNow()
                PlayerSession.shared.exit()
                return true
            }
            withAnimation(.spring(response: 0.35)) { nowPlaying.minimize() }
            return true
        case .playPause:
            guard let toggle = store.audioProgressStore?.togglePauseAction else { return false }
            toggle()
            chromeState.reportInteraction()
            return true
        case .seekForward:
            return dpadScrub.step(+1, store: store)
        case .seekBackward:
            return dpadScrub.step(-1, store: store)
        default:
            // subtitles / audioTracks / aspectRatio / record / sleepTimer /
            // openSearch / restartProgram / jumpToLive / stopPlayback: no
            // bare-player surface yet - the press falls through unhandled
            // rather than silently half-working.
            return false
        }
    }
    #endif

    private func summonConnectionIssueChrome() {
        chromeState.setPinned(true, reason: .connectionIssue)
        chromeState.reportInteraction()
        focusedTileID = nil
        Task { @MainActor in
            await Task.yield()
            if chromeState.isVisible && !showTVOptions {
                focusedChrome = .retry
            }
        }
    }

    /// Shared Menu/Back handler for the multiview container. Called
    /// from both the container's own `.onExitCommand` (when focus is
    /// inside the focusSection) and `.onReceive(.playerBackPress)`
    /// (when focus is outside, typically the guide cell still
    /// holding focus after Play/Pause re-expanded the mini player).
    /// Routing both inputs to the same method means the chrome cycle
    /// is identical regardless of where focus actually sits.
    ///
    /// Menu stack, innermost → outermost:
    ///   0. Options panel open  → close panel. v1.6.12 (GH #11
    ///                            follow-up): the panel has its own
    ///                            `.onExitCommand` that dismisses it,
    ///                            but if the user scrolls down past
    ///                            the last focusable row inside the
    ///                            panel, tvOS lets focus escape to
    ///                            the chrome below. Back then bubbles
    ///                            past the panel's handler and lands
    ///                            here, without this branch the
    ///                            press would fall through to
    ///                            "minimize" and the panel would stay
    ///                            stuck on-screen. Catching it
    ///                            unconditionally at the top of the
    ///                            stack means Back always closes the
    ///                            panel first regardless of where
    ///                            focus drifted to.
    ///   1. Already minimized   → no-op (#42 Part 5). Menu/Back while
    ///                            minimized is owned by HomeView (Part 3):
    ///                            single Back expands, double jumps to top.
    ///   2. Fullscreen tile     → collapse back to grid.
    ///   3. Relocate mode       → cancel relocate.
    ///   4. Chrome hidden       → first Menu press summons the
    ///                            bottom UI (Options pill, Add
    ///                            Stream, transport bar). Per user
    ///                            request, D-pad moves do NOT summon
    ///                            chrome, Menu is the dedicated
    ///                            summon gesture.
    ///   5a. Chrome visible at N=1 (unified single-stream)
    ///                          → MINIMIZE to the corner mini
    ///                            player. The user then sees the
    ///                            guide with the stream still
    ///                            playing; further Menu on the guide
    ///                            expands it (single Back) or jumps to
    ///                            the top channel (double Back), #42 P3/P5.
    ///   5b. Chrome visible at N≥2 → "Exit Multiview?" confirmation.
    ///                            Guard against accidental Menu-
    ///                            spams that would otherwise tear
    ///                            down a carefully arranged grid.
    /// A left/right hold crossed the 0.4s threshold: start the scrub
    /// repeat loop. Eligibility mirrors the discrete-press paths,
    /// chrome hidden (HUD scrub) or the timeline band focused. The
    /// press-down already delivered one discrete step via
    /// `.onMoveCommand` before recognition (can't be prevented; same
    /// story as the guide's hold-Right), which simply becomes the
    /// first step of the hold. `holdActive` stops any move events
    /// delivered during the hold from double-stepping.
    private func startScrubHold(_ dir: Int) {
        guard store.tiles.count == 1, !nowPlaying.isMinimized, !playerOverlayOpen,
              !chromeState.isVisible || focusedChrome == .timeline else { return }
        scrubHoldTask?.cancel()
        dpadScrub.holdActive = true
        scrubHoldTask = Task { @MainActor in
            var stepped = false
            while !Task.isCancelled {
                if chromeState.isVisible { chromeState.reportInteraction() }
                guard dpadScrub.step(dir, store: store) else {
                    #if os(tvOS)
                    // Remote Control #195: a hold with NO scrubbable mode
                    // (plain live, rewind off) dispatches the mapped
                    // leftLong/rightLong instead (default: hold-Left =
                    // minimize to guide, hold-Right = program info). Only
                    // on the very first step - a scrub that ran and hit
                    // its edge must not suddenly minimize the player.
                    if !stepped, barePlayerState {
                        let slot: RemoteSlot = dir < 0 ? .leftLong : .rightLong
                        executePlayerAction(RemoteControlHints.resolvedPlayerAction(slot))
                    }
                    #endif
                    break
                }
                stepped = true
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    #if os(tvOS)
    /// Remote Control #195: mapped Up/Down/Select long-press dispatch.
    /// The Up/Down short-press flip queues behind a 300ms debounce; a
    /// recognized hold (0.25s) that actually EXECUTES its action cancels
    /// the pending flip so a hold never also surfs. An unrunnable mapped
    /// action (e.g. openSearch, which has no tvOS surface) leaves the
    /// pending flip alone, degrading to the short behavior.
    private func handlePlayerLongPress(_ type: UIPress.PressType) {
        let slot: RemoteSlot
        switch type {
        case .upArrow: slot = .upLong
        case .downArrow: slot = .downLong
        case .select: slot = .okLong
        default: return
        }
        let action = RemoteControlHints.resolvedPlayerAction(slot)
        guard action != .none else { return }
        if executePlayerAction(action), slot == .upLong || slot == .downLong {
            nowPlaying.cancelPendingChannelChange()
        }
    }
    #endif

    private func stopScrubHold() {
        scrubHoldTask?.cancel()
        scrubHoldTask = nil
        dpadScrub.holdActive = false
    }

    private func handleMenuPress(source: String) {
        // The exit dialog is up: Menu cancels it, nothing else.
        if showExitConfirmation {
            exitDialogDismissReason = "menu (backstop, \(source))"
            showExitConfirmation = false
            chromeState.reportInteraction()
            return
        }
        // GH #71: Menu while digits are buffered only clears the entry.
        if ChannelNumberEntry.shared.cancelPendingDigits() { return }
        DebugLogger.shared.log(
            "[MV-Cmd] tvOS Menu source=\(source) | showTVOptions=\(showTVOptions) showStreamInfo=\(showStreamInfo) isMinimized=\(nowPlaying.isMinimized) chromeVisible=\(chromeState.isVisible) tiles=\(store.tiles.count) fullscreenTile=\(store.fullscreenTileID ?? "nil") relocating=\(store.relocatingTileID ?? "nil")",
            category: "Playback", level: .info
        )
        // Logan 2026-09-14: second press of a double Back. Only non-nil
        // while the solo-player minimize below is waiting out its 0.4s
        // window, so this never changes any other Menu behavior. Closing
        // here means no mini player is ever created.
        if nowPlaying.consumeDoubleBackClose() {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: DOUBLE Back within window → cancel minimize + exit session",
                category: "Playback", level: .info
            )
            PlayerSession.shared.exit()
            return
        }
        // Remote Control #195 overlays FIRST: Back closes the whole
        // Channels/Recents overlay from any stage (Logan 2026-08-06:
        // Right steps out one layer at a time, Back exits fully).
        // Handled here as well as in the overlay's own .onExitCommand
        // because the press can also arrive through the MainTabView
        // relay (.playerBackPress) when focus hasn't settled inside
        // the overlay - the ladder below didn't know the overlays
        // existed, which read as a completely dead Back button (ATV
        // repro 2026-08-06).
        if showChannelsOverlay || showRecentsOverlay {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: player overlay open → close it",
                category: "Playback", level: .info
            )
            withAnimation(.easeInOut(duration: 0.2)) {
                showChannelsOverlay = false
                showRecentsOverlay = false
            }
            return
        }
        // v1.6.15.x: Stream Info overlay catches Back BEFORE the
        // Options-panel branch. Stream Info is opened FROM the
        // Options panel and persists after the panel dismisses, so
        // a Back press while Stream Info is up should close the
        // info card first; if the user wants to leave the chrome
        // entirely, a second Back gets them there.
        if showStreamInfo {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: Stream Info open → close it",
                category: "Playback", level: .info
            )
            withAnimation(.easeInOut(duration: 0.15)) {
                showStreamInfo = false
            }
            chromeState.reportInteraction()
            return
        }
        if switchStreamRowLifted {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: Switch Stream row lifted → the picker cancels the move",
                category: "Playback", level: .info
            )
            return
        }
        if showTVOptions {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: TVOptions panel open → close panel",
                category: "Playback", level: .info
            )
            withAnimation(.easeInOut(duration: 0.15)) {
                showTVOptions = false
            }
            // Keep chrome alive so the user lands on the Options pill
            // they just dismissed from rather than a fading bottom
            // bar, same UX choice as the panel's own .onExitCommand
            // for in-panel dismiss.
            chromeState.reportInteraction()
            return
        }
        if nowPlaying.isMinimized {
            // #42 Part 5: the close-mini-player gesture is removed. Menu/Back
            // while minimized is owned entirely by HomeView.handleMenuPress
            // (Part 3: single Back expands the mini, double Back jumps to the
            // top channel), the container no longer tears playback down here.
            // This branch is normally unreachable anyway (the container is
            // `.disabled` while minimized, and HomeView only relays
            // `.playerBackPress` from its non-minimized branch), so it is a
            // defensive no-op rather than a teardown.
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: minimized → ignored (close-mini gesture removed, #42 P5)",
                category: "Playback", level: .info
            )
            return
        } else if store.fullscreenTileID != nil {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: fullscreen tile → collapse to grid",
                category: "Playback", level: .info
            )
            store.fullscreenTileID = nil
        } else if store.relocatingTileID != nil {
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: relocate mode → cancel",
                category: "Playback", level: .info
            )
            store.relocatingTileID = nil
        } else if chromeState.isVisible, !chromeState.isPinned,
                  store.tiles.count == 1 {
            // Back with chrome up on ANY solo session (Live, VOD, DVR,
            // catch-up - Logan 2026-08-26: "everywhere") just dismisses
            // the chrome; the NEXT Back, with chrome hidden, runs the
            // session action below (VOD/catch-up exit, live minimize).
            // Pinned chrome (Options panel, connection issue) falls
            // through - those states own their own Back handling.
            // N>=2 multiview keeps chrome-visible Back = exit confirm,
            // or its exit would become unreachable.
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: solo chrome visible → hide chrome",
                category: "Playback", level: .info
            )
            chromeState.hideNow()
        } else if !chromeState.isVisible
            && !PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1 {
            // Logan 2026-10-11: the N>=2 grid no longer has a bottom chrome
            // on tvOS (the counter, + and X were unreachable), so Menu at
            // N>=2 goes straight to the Leave Multiview prompt below with no
            // summon step. Only the legacy (non-unified) N=1 path still
            // summons chrome here.
            // #42 Part 4: only the N>=2 multiview grid uses Menu to SUMMON chrome.
            // At N=1 (single-stream) Select summons chrome (MultiviewTileView) and
            // chrome auto-fades after 5s, so Menu skips this branch and falls
            // through to minimize below, a single Back returns to the guide +
            // mini-player in one press (Android-TV parity).
            DebugLogger.shared.log(
                "[MV-Cmd]   → branch: legacy N=1 chrome hidden → summon chrome",
                category: "Playback", level: .info
            )
            chromeState.reportInteraction()
        } else {
            let isSoleStreamUnified = PlaybackFeatureFlags.useUnifiedPlayback
                && store.tiles.count == 1
            if isSoleStreamUnified {
                if store.catchupTile != nil {
                    // Catch-up replay has no corner-mini model: Menu
                    // exits the session back to the guide, matching the
                    // legacy cover's Back behavior (task #147).
                    DebugLogger.shared.log(
                        "[MV-Cmd]   → branch: catch-up N=1 → exit session",
                        category: "Playback", level: .info
                    )
                    PlayerSession.shared.exit()
                    return
                }
                if store.vodSoloTile != nil {
                    // VOD has no corner-mini model either (Logan
                    // 2026-08-26): Back saves the exact position and
                    // returns to the previous screen, like catch-up.
                    DebugLogger.shared.log(
                        "[MV-Cmd]   → branch: VOD N=1 → save progress + exit session",
                        category: "Playback", level: .info
                    )
                    store.saveVODProgressNow()
                    PlayerSession.shared.exit()
                    return
                }
                DebugLogger.shared.log(
                    "[MV-Cmd]   → branch: N=1 fallthrough → minimize (reachable with chrome hidden; #42 Part 4)",
                    category: "Playback", level: .info
                )
                // Logan 2026-09-14 (reworked): DEFER the minimize by 0.4s so
                // a second Menu/Back can turn this into a full close instead
                // of minimizing and then tearing the mini down. The second
                // press is caught at the top of this function
                // (consumeDoubleBackClose); if none arrives the block below
                // runs exactly as before.
                NowPlayingManager.shared.scheduleMinimize {
                    NowPlayingManager.shared.minimize()
                    // Back-flow step 2: with the player now in the corner mini,
                    // land guide focus on the channel just watched (its NOW cell)
                    // so the user resumes browsing from there, not row 0. The
                    // .forceGuideFocus handler targets lastPlayedChannelID and
                    // scrolls it to center; deferred so the minimize spring
                    // settles and the guide becomes the active focus context.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        NotificationCenter.default.post(name: .forceGuideFocus, object: nil)
                    }
                }
            } else {
                DebugLogger.shared.log(
                    "[MV-Cmd]   → branch: N>=2 → confirm exit (chromeVisible=\(chromeState.isVisible))",
                    category: "Playback", level: .info
                )
                // Never re-present while it is already up.
                if !showExitConfirmation {
                    exitDialogSource = "Menu (\(source))"
                    showExitConfirmation = true
                }
            }
        }
    }
    #endif

    // MARK: - Grid

    @ViewBuilder
    private var gridArea: some View {
        // `isSoleTile` is N=1, the tile is effectively the whole
        // player. `MultiviewTileView` reads it to suppress its own
        // corner chrome (audio badge, label strip, close X) so the
        // container-level `PlaybackChromeOverlay` can paint a
        // top-bar Close + Title without duplicating per-tile chrome.
        // Gated on the unified-playback feature flag so legacy
        // multiview users who hit N=1 mid-session (by removing a
        // tile from N=2) keep ALL their per-tile chrome including
        // the close ×, otherwise they'd have no way to remove the
        // last tile. User-facing fullscreen-within-grid
        // (fullscreenTileID set) is still technically N>1 behind
        // the scenes, so we leave `isSoleTile = false` there.
        let isSole = PlaybackFeatureFlags.useUnifiedPlayback && store.tiles.count == 1 && !compositeKeepsGrid

        if let fullscreenID = store.fullscreenTileID,
           let fullscreenTile = store.tiles.first(where: { $0.id == fullscreenID }) {
            // Fullscreen-within-grid: render only that tile at full
            // size. The menu button / Esc still works because the
            // menu action flips `fullscreenTileID` back to nil. Other
            // tiles keep decoding (no pause) so when we come back
            // they're already at live edge.
            MultiviewTileView(tile: fullscreenTile, store: store)
        } else {
            let grid = MultiviewLayoutView(tiles: store.tiles, spacing: tileSpacing, spotlightTileID: store.spotlightTileID, layoutMode: layoutMode, keepGridAtOne: compositeKeepsGrid) { tile in
                #if os(tvOS)
                MultiviewTileView(tile: tile, store: store, isSoleTile: isSole)
                    // Issue #30: during Move Tile (relocate) mode prefer focus
                    // on the tile being moved, so when the context menu
                    // dismisses tvOS's focus pass lands directly on it and the
                    // FIRST D-pad press reaches .onMoveCommand and swaps. The
                    // old code only ever preferred the audio tile here, so the
                    // menu-dismiss pass yanked focus off the moving tile and the
                    // first arrow was swallowed re-realizing focus (the async
                    // re-focus below then fixed it, but only by the 2nd press).
                    // Gated off `chromeState.isVisible` (the long-standing
                    // "can't focus chrome on first Menu summon" fix): while
                    // the bottom chrome is up the tile must STOP being the
                    // preferred default of focusNS, or the focus engine
                    // keeps re-picking it and the chrome pills never get
                    // focus. Relocate implies chrome hidden, so Move-Tile
                    // behavior is unchanged.
                    .prefersDefaultFocus((store.relocatingTileID ?? store.audioTileID) == tile.id && !chromeState.isVisible, in: focusNS)
                    // Bind each tile to the container's `focusedTileID`
                    // `@FocusState`. Normal navigation: the binding
                    // tracks the focus engine (SwiftUI updates the
                    // published value as focus moves). Relocate mode:
                    // we programmatically SET the binding below (see
                    // `.onChange(of: store.relocatingTileID)`) which
                    // forces focus onto the tile the user wants to
                    // move, so D-pad presses reach that tile's
                    // `.onMoveCommand` and actually trigger swaps.
                    .focused($focusedTileID, equals: tile.id)
                #else
                MultiviewTileView(tile: tile, store: store, isSoleTile: isSole)
                #endif
            }
            #if os(tvOS)
            grid
                .focusSection()
                .focusScope(focusNS)
                // When the user picks "Move Tile" in the context
                // menu, the menu dismisses and tvOS re-evaluates
                // focus. `prefersDefaultFocus` then yanks focus to
                // the audio tile, stranding relocate mode on an
                // unfocused tile. Detecting the relocate-start edge
                // here and re-asserting focus on the relocating tile
                // is what makes "Move Tile → D-pad → swap" actually
                // work. The reassertion is asynchronous via a tiny
                // Task.yield so it runs AFTER tvOS's own focus pass
                // completes, otherwise our write can be overridden.
                .onChange(of: store.relocatingTileID) { oldID, newID in
                    handleRelocateEdge(from: oldID, to: newID)
                }
            #else
            grid
            #endif
        }
    }

    /// Short log-friendly name for `ProcessInfo.ThermalState`,
    /// `String(describing:)` on the raw enum prints "nominal" which
    /// is already what we want, but using a small function keeps
    /// future-proofing simple if Apple adds a new case.
#if os(tvOS)
    /// Extracted from the inline .onPlayPauseCommand closure: the
    /// container's modifier chain is at the Xcode 26 Release
    /// type-checker budget (archive timeout). Behavior unchanged.
    private func handleTVPlayPauseCommand() {
            // Siri Remote Play/Pause routing:
            //   - Mini state (container is collapsed to corner) →
            //     EXPAND back to full-screen. The container-level
            //     handler fires even when the outer wrapper is
            //     `.disabled`/hit-testing-off, so we need to
            //     explicitly short-circuit here to reach
            //     `nowPlaying.expand()`. Without this the handler
            //     would toggle pause on the tile while it's still
            //     in the corner, confusing.
            //   - Full-screen state → toggle pause on the audio
            //     tile's mpv handle. Ported from the legacy
            //     PlayerView path (PlayerView.swift ~line 625).
            //     `audioProgressStore` resolves to whichever tile
            //     currently owns audio (tile 0 at N=1, the
            //     user-picked tile at N≥2).
            //
            // In the full-screen case we also call
            // `reportInteraction()` so the scrubber/overlay reflects
            // the new pause state immediately, matches the legacy
            // `showControls = true` after a Play/Pause.
            if NowPlayingManager.shared.isMinimized {
                DebugLogger.shared.log(
                    "[MV-Cmd] tvOS Play/Pause → expand (was mini)",
                    category: "Playback", level: .info
                )
                withAnimation(.spring(response: 0.35)) {
                    NowPlayingManager.shared.expand()
                }
            } else if barePlayerState,
                      RemoteControlHints.resolvedPlayerAction(.playPause) != .playPause,
                      executePlayerAction(RemoteControlHints.resolvedPlayerAction(.playPause)) {
                // Remote Control #195: a REMAPPED Play/Pause slot runs its
                // mapped action on the bare player; the default (and any
                // non-bare state: chrome up, N>1, replay) keeps the
                // toggle below.
            } else if let ps = store.audioProgressStore {
                DebugLogger.shared.log(
                    "[MV-Cmd] tvOS Play/Pause → toggle pause on audio tile\(ps.togglePauseAction == nil ? " (between pipelines)" : "")",
                    category: "Playback", level: .info
                )
                ps.userTogglePause()
                chromeState.reportInteraction()
            }
    }
#endif

#if os(tvOS)
    /// Pins focus on the tile being moved. A single write right after the
    /// relocate edge lost to the context menu's dismiss pass (Apple TV log
    /// 2026-10-11 17:02:54-55: relocate entered with focus still on
    /// _UIContextMenuCell, so the first arrow only moved focus and did not
    /// swap), and after a swap the engine drifted to another tile
    /// (17:02:57.010). Re-assert over the dismiss/settle window while the
    /// same tile is still relocating.
    private func reassertRelocateFocus(_ id: String) {
        Task { @MainActor in
            await Task.yield()
            for delay in [0.0, 0.15, 0.35, 0.7] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard store.relocatingTileID == id else { return }
                if focusedTileID != id { focusedTileID = id }
            }
        }
    }

    /// Move Tile enter/exit. While a tile is moving, every Siri Remote
    /// press is taken at the UIApplication.sendEvent level
    /// (`MultiviewRelocateInput`) BEFORE the focus engine sees it, so the
    /// first arrow after choosing Move Tile is not spent moving focus out
    /// of the dismissing context menu (Apple TV log 2026-10-11 17:25:58.608:
    /// LEFT moved focus _UIContextMenuCell -> tile, no swap), and each
    /// arrow is exactly one swap with focus never drifting. Android parity:
    /// MultiviewScreen.kt relocate mode (arrows swap, OK or Back finish).
    private func handleRelocateEdge(from oldID: String?, to newID: String?) {
        if let newID {
            let slot = store.tiles.firstIndex(where: { $0.id == newID }) ?? -1
            DebugLogger.shared.log(
                "[MV-Tile] move enter tile=\(newID) slot=\(slot) tiles=\(store.tiles.count) layout=\(layoutMode)",
                category: "Playback", level: .info
            )
            MultiviewRelocateInput.handler = { press in
                guard store.relocatingTileID != nil else { return false }
                switch press {
                case .leftArrow:  handleTVMoveCommand(.left)
                case .rightArrow: handleTVMoveCommand(.right)
                case .upArrow:    handleTVMoveCommand(.up)
                case .downArrow:  handleTVMoveCommand(.down)
                case .select, .menu:
                    let id = store.relocatingTileID ?? "nil"
                    let slot = store.tiles.firstIndex(where: { $0.id == id }) ?? -1
                    DebugLogger.shared.log(
                        "[MV-Tile] move exit via=\(press == .select ? "select" : "menu") tile=\(id) slot=\(slot)",
                        category: "Playback", level: .info
                    )
                    store.relocatingTileID = nil
                default:
                    return false
                }
                return true
            }
            reassertRelocateFocus(newID)
        } else {
            MultiviewRelocateInput.handler = nil
            if let oldID {
                DebugLogger.shared.log(
                    "[MV-Tile] move ended tile=\(oldID) slot=\(store.tiles.firstIndex(where: { $0.id == oldID }) ?? -1)",
                    category: "Playback", level: .info
                )
                // Leave focus on the moved tile where it now sits.
                focusedTileID = oldID
            }
        }
    }

    /// Extracted from the inline .onMoveCommand closure (Xcode 26
    /// Release type-checker budget on the container chain).
    private func handleTVMoveCommand(_ direction: MoveCommandDirection) {
        // Relocate mode takes priority: when the user picked
        // "Move Tile" from the context menu we need D-pad presses
        // to swap the relocating tile with its neighbour
        // regardless of where tvOS thinks focus is. Handling this
        // at the CONTAINER level (instead of the individual
        // tile's `.onMoveCommand`) dodges the "focus drifted to
        // the audio tile after context-menu dismiss" race:
        // `.onMoveCommand` on a `.focusSection()` fires for any
        // D-pad event while focus is anywhere inside the scope,
        // so the swap runs even if focus is technically on a
        // different tile. The tile's own `.onMoveCommand` stays
        // for historical compatibility (harmless no-op in the
        // common case).
        if let relocatingID = store.relocatingTileID,
           let idx = store.tiles.firstIndex(where: { $0.id == relocatingID }) {
            let neighborDir: MultiviewGridMath.NeighborDirection
            switch direction {
            case .left:  neighborDir = .left
            case .right: neighborDir = .right
            case .up:    neighborDir = .up
            case .down:  neighborDir = .down
            @unknown default: return
            }
            // Neighbor by the layout ON SCREEN (layout mode + spotlight),
            // not the `.auto` table: a 3-tile row in the auto table is big
            // left + stacked right, so Left from the right tile used to
            // jump straight to slot 0 (Apple TV log 2026-10-11 17:26:01).
            // Android's rule: MultiviewScreen.kt neighborOf over
            // resolvedRects with spacing 0.
            let rects = MultiviewLayoutView<EmptyView>.resolvedRects(
                tiles: store.tiles,
                spotlightTileID: store.spotlightTileID,
                layoutMode: layoutMode,
                in: CGSize(width: 1920, height: 1080),
                spacing: 0
            ).rects
            if let neighborIdx = MultiviewGridMath.physicalNeighbor(
                of: idx,
                in: rects,
                direction: neighborDir,
                spacing: 0
            ) {
                let neighborID = store.tiles[neighborIdx].id
                DebugLogger.shared.log(
                    "[MV-Tile] move swap dir=\(neighborDir) tile=\(relocatingID) from slot=\(idx) to slot=\(neighborIdx) neighbor=\(neighborID)",
                    category: "Playback", level: .info
                )
                store.swap(relocatingID, neighborID)
                // Keep focus pinned on the relocating tile after
                // the swap, its array index changed but its id
                // didn't, so the `.focused($focusedTileID)`
                // binding keeps working. Reasserting here covers
                // the case where tvOS's post-swap focus pass
                // tried to move focus elsewhere.
                focusedTileID = relocatingID
                reassertRelocateFocus(relocatingID)
            } else {
                DebugLogger.shared.log(
                    "[MV-Tile] move edge dir=\(neighborDir) tile=\(relocatingID) slot=\(idx) (no neighbor)",
                    category: "Playback", level: .info
                )
            }
            return
        }
        // Remote Control #195: on the BARE fullscreen live player
        // (sole tile, no replay, chrome hidden, no scrub, no
        // overlay/sheet) the short-press D-pad slots resolve
        // through the user's remote map instead of the old
        // hardcoded scheme. Default map: Up/Down = channel surf,
        // Left = Channels overlay (Apple GH #54), Right =
        // last-channel zap. The pre-initiative behaviour lives on
        // as `RemoteControlMap.legacyScheme` slot values a user
        // can restore per-slot in Settings > Remote Control.
        #if os(tvOS)
        // VOD/DVR sessions (Logan 2026-08-26): a D-pad press while
        // chrome is HIDDEN only SUMMONS chrome - left/right used to
        // scrub the timeline immediately (and up/down fell into the
        // remote map). Scrubbing now lives on the visible chrome's
        // timeline band and hold-to-scrub; catch-up keeps its
        // always-scrubs Android-parity behavior.
        //
        // GH #94 + PR 101 parity (same order as PlayerView): with the
        // chrome hidden, Left/Right on VOD first honors a CUSTOM remote
        // map that assigns the short slot a seek, then Player > Skip
        // Without Controls (skip by the Skip Back / Forward intervals),
        // then the default (summon chrome). Select still opens controls.
        if store.vodSoloTile != nil, !chromeState.isVisible,
           !dpadScrub.active, !dpadScrub.holdActive {
            if direction == .left || direction == .right,
               let ps = store.audioProgressStore, let seek = ps.seekAction {
                let isLeft = direction == .left
                let remote = RemoteControlStore.shared.map
                let mapped: PlayerRemoteAction? = remote.preset == .custom
                    ? remote.playerAction(isLeft ? .leftShort : .rightShort) : nil
                let skipBack: Bool?
                if mapped == .seekBackward { skipBack = true }
                else if mapped == .seekForward { skipBack = false }
                else if UserDefaults.standard.bool(forKey: RemoteControlStore.skipWithoutControlsKey) {
                    skipBack = isLeft
                } else { skipBack = nil }
                if let skipBack {
                    seek(skipBack
                         ? max(0, ps.currentMs - SkipIntervals.backMs)
                         : ps.currentMs + SkipIntervals.forwardMs)
                    return
                }
            }
            chromeState.reportInteraction()
            return
        }
        if barePlayerState {
            let slot: RemoteSlot? = {
                switch direction {
                case .up: return .upShort
                case .down: return .downShort
                case .left: return .leftShort
                case .right: return .rightShort
                @unknown default: return nil
                }
            }()
            if let slot {
                let action = RemoteControlHints.resolvedPlayerAction(slot)
                // Honor the pre-map App Behaviors flip toggle: users
                // who turned the Apple TV channel flip OFF keep
                // up/down inert even under the default map (the
                // toggle predates the map and still syncs).
                let flipSuppressed = (action == .channelUp || action == .channelDown)
                    && !appleTVChannelFlip
                if !flipSuppressed, executePlayerAction(action) {
                    return
                }
            }
        }
        #endif
        // D-pad left/right = direct timeline step while a REPLAY is
        // on (catch-up always scrubs, matching Android) or a scrub
        // is already engaged (HUD up). Plain-live scrub entry moved
        // to hold-Left/Right (ScrubHoldDetector below) when the
        // map assigns short-Left/Right elsewhere; remapping
        // leftShort/rightShort back to seek restores the old
        // single-press behaviour.
        if store.tiles.count == 1,
           !nowPlaying.isMinimized,
           !chromeState.isVisible,
           !playerOverlayOpen,
           !dpadScrub.holdActive,   // hold loop already stepping
           direction == .left || direction == .right,
           dpadScrub.step(direction == .left ? -1 : +1, store: store) {
            return
        }
        // Normal navigation: just wake the focus indicator.
        chromeState.reportFocusActivity()
    }

    /// Extracted from the inline .onExitCommand closure (same
    /// type-checker budget note as handleTVMoveCommand).
    private func handleTVExitCommand() {
        handleMenuPress(source: "onExitCommand")
    }
#endif

    /// Thermal watch for the container's lifetime (named function, not
    /// an inline .task closure: the modifier chain is at the Xcode 26
    /// Release type-checker budget and inlining this timed out the
    /// archive). The observer posts on the main thread per Apple docs,
    /// so direct @MainActor writes are fine; the initial state primes
    /// the flag for the "already hot when user opens multiview" case.
    @Sendable private func watchThermalState() async {
        store.thermalState = ProcessInfo.processInfo.thermalState
        DebugLogger.shared.log(
            "[MV-Thermal] initial arrival=\(thermalStateName(store.thermalState))",
            category: "Playback", level: .info
        )
        for await _ in NotificationCenter.default.notifications(
            named: ProcessInfo.thermalStateDidChangeNotification
        ) {
            let new = ProcessInfo.processInfo.thermalState
            let old = store.thermalState
            store.thermalState = new
            let line = "[MV-Thermal] state \(thermalStateName(old))→\(thermalStateName(new)) tiles=\(store.tiles.count)"
            DebugLogger.shared.log(line, category: "Playback", level: .warning)
        }
    }

    private func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair:    return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    // MARK: - Stream Info overlay (v1.6.15.x)

    /// Platform-specific Stream Info card placement. tvOS sits at
    /// bottom-left so it doesn't overlap the top-left
    /// `ChannelInfoBanner`. iPhone hugs the top-left below the
    /// Dynamic Island / status bar via the same `iOSDynamicTopInset`
    /// calc the banner uses. iPad lands center-top because there's
    /// room. iOS gets a close (×) button so the user doesn't have
    /// to re-open Options just to dismiss the card.
    @ViewBuilder
    private func streamInfoOverlay(audioStore: PlayerProgressStore) -> some View {
        #if os(tvOS)
        VStack {
            Spacer()
            HStack {
                StreamInfoCardView(info: audioStore.streamInfo)
                    .padding(.leading, 40)
                    .padding(.bottom, 32)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        #else
        VStack {
            HStack {
                streamInfoCardWithCloseButton(audioStore: audioStore)
                    .padding(.leading, 8)
                    .padding(.top, iOSStreamInfoTopInset)
                Spacer()
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // v1.6.18: same safe-area carve-out as the chrome overlay
        // see PlaybackChromeOverlay.swift for the rationale. The
        // `iOSStreamInfoTopInset` formula was designed against an
        // absolute screen-top reference; v1.6.17's iPhone safe-
        // area fix made the parent honor safe area, which would
        // otherwise double-count the Dynamic Island clearance and
        // float the Stream Info card too far down in iPhone
        // portrait.
        .ignoresSafeArea(edges: .top)
        #endif
    }

    #if !os(tvOS)
    /// iOS / iPadOS Stream Info card with an inline close (×)
    /// button. The card itself reads taps; the surrounding overlay
    /// stays hit-test-disabled so the user can still tap through
    /// to the underlying chrome / video.
    @ViewBuilder
    private func streamInfoCardWithCloseButton(audioStore: PlayerProgressStore) -> some View {
        ZStack(alignment: .topTrailing) {
            StreamInfoCardView(info: audioStore.streamInfo)
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showStreamInfo = false
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))  // glyph in a fixed box: not text, stays fixed
                        .foregroundStyle(.white)
                }
                .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close stream info")
            .offset(x: 10, y: -10)
        }
    }

    /// iPhone / iPad top inset for the Stream Info card. Mirrors
    /// `PlaybackChromeOverlay.dynamicTopInset` so the card always
    /// clears the Dynamic Island, notch, or compact status bar
    /// without device-specific branching.
    private var iOSStreamInfoTopInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first
        let windowInset: CGFloat = {
            guard let scene else { return 0 }
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                return key.safeAreaInsets.top
            }
            return scene.windows.first?.safeAreaInsets.top ?? 0
        }()
        let statusBarHeight = scene?.statusBarManager?.statusBarFrame.height ?? 0
        let idiomIsPhone = UIDevice.current.userInterfaceIdiom == .phone
        let isLandscapePhone: Bool = {
            guard idiomIsPhone else { return false }
            return scene?.interfaceOrientation.isLandscape ?? false
        }()
        let floor: CGFloat = isLandscapePhone ? 20 : 48
        // +12pt breathing room past whichever inset is reported,
        // so the close button doesn't kiss the Dynamic Island.
        return max(max(windowInset, statusBarHeight) + 12, floor)
    }
    #endif

    // MARK: - Thermal banner

    private var thermalBanner: some View {
        VStack {
            HStack {
                Spacer()
                Label(
                    "Device is hot, can't add more streams right now",
                    systemImage: "thermometer.high"
                )
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.red.opacity(0.9)))
                Spacer()
            }
            .padding(.top, 12)
            Spacer()
        }
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: store.isThermallyStressed)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Device is hot, cannot add more streams")
        .allowsHitTesting(false)
        .onAppear {
            // Announce on arrival, `.task` in the container already
            // posts the state change to the store, but VoiceOver
            // needs an explicit notification; the banner's visual
            // insertion doesn't trigger an announcement.
            #if canImport(UIKit)
            UIAccessibility.post(
                notification: .announcement,
                argument: "Device is hot. Cannot add more streams right now."
            )
            #endif
        }
    }

    // MARK: - Relocate banner

    private var relocateBanner: some View {
        // Banner text differs per-platform because the input model
        // does: tvOS drives swaps from the Siri Remote D-pad
        // (handled in `MultiviewContainerView.onMoveCommand`), iPad
        // commits swaps by tapping a second tile (handled in
        // `MultiviewTileView.tappableRegion.onTapGesture`). Keep
        // the orange capsule styling identical so the visual
        // affordance reads the same across devices.
        #if os(tvOS)
        let message = "Move Tile · arrows to move · OK or Back to finish"
        #else
        let message = "Tap a tile to swap"
        #endif
        return VStack {
            HStack {
                Spacer()
                Label(
                    message,
                    systemImage: "arrow.up.and.down.and.arrow.left.and.right"
                )
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(Color.orange.opacity(0.9))
                )
                Spacer()
            }
            .padding(.top, 12)
            Spacer()
        }
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: store.relocatingTileID)
        .allowsHitTesting(false)
    }
}

// MARK: - Chrome auto-fade state

/// Tracks whether multiview's supplementary chrome (transport bar,
/// per-tile audio badge, per-tile channel-name strip) is currently
/// visible. After 5s of inactivity the chrome fades out so the
/// video grid is unobstructed; the next user interaction fades it
/// back in and restarts the timer.
///
/// "Interaction" means:
/// - iPad: any tap (container's `.simultaneousGesture` catches the
///   tap alongside whatever tile gesture it may belong to)
/// - tvOS: any D-pad move OR any button action (the button's
///   action closure calls `reportInteraction()` before running)
///
/// Focus rings and relocate rings are NOT part of the faded chrome
/// they stay visible because they're critical navigation
/// feedback, not decorative chrome.
@MainActor
final class MultiviewChromeState: ObservableObject {
    /// `true` while the chrome should be visible; `false` once the
    /// 5s idle timer fires. SwiftUI observers wrap this in an
    /// `.animation` so the transition is a fade, not a snap.
    ///
    /// **Chrome** here means the heavy UI: bottom transport bar, the
    /// Options / Add-Stream pills, the N=1 scrubber, etc. It does NOT
    /// include the per-tile focus ring, that's governed by
    /// `focusIndicatorVisible` below so the user can navigate
    /// between tiles without the bottom bar swinging in every time.
    ///
    /// Starts at `false`, the user sees a clean, flush stream on
    /// mount and only the explicit Menu-button press summons the
    /// chrome. Previously this was `true` with an auto-fade to
    /// hidden after 5 s, but that meant Menu pressed *during* the
    /// initial visible window fell through to the "chrome is up, so
    /// this must be the 2nd press → minimize" branch, which looked
    /// like Menu did nothing because the chrome was so subtle the
    /// user hadn't perceived it as "up" yet.
    @Published var isVisible: Bool = false

    /// `true` while the per-tile focus indicator (accent-colored
    /// ring, scale, shadow) should be visible. Bumps on every D-pad
    /// move via `reportFocusActivity()`, fades back after 5s idle.
    ///
    /// Kept separate from `isVisible` so d-pad navigation doesn't
    /// drag the transport bar in with it, the user asked for a
    /// less-jarring "highlight only" experience where the streams
    /// stay full-screen while focus moves between them, and only the
    /// Menu button summons the bottom UI.
    @Published var focusIndicatorVisible: Bool = true

    /// v1.6.12: when `true`, `isVisible` is pinned to `true` and the
    /// auto-hide task is suppressed regardless of how much time has
    /// passed since the last interaction. Used by `MultiviewContainerView`
    /// while the TVOptions panel is open, without it the chrome
    /// would fade out 5s after the panel was summoned, which left
    /// the panel hovering on a fully-faded background and the user
    /// unable to dismiss back to the chrome state. Toggle via
    /// `setPinned(_:)` so any in-flight hide task is cancelled
    /// atomically with the flag change.
    @Published private(set) var isPinned: Bool = false

    /// Distinct reasons the chrome may be pinned. The pin is reference-counted
    /// over these so two independent owners can't clobber each other: closing
    /// the Options panel must NOT unpin a chrome that a live connection issue is
    /// still holding, and a recovering connection issue must NOT unpin a chrome
    /// the Options panel is still holding. `isPinned` is true while ANY reason
    /// is active (2026-07-13 review, the pre-existing single-Bool pin leaked
    /// across these owners and stranded the transport bar visible at N>=2).
    enum PinReason { case options, connectionIssue }
    private var pinReasons: Set<PinReason> = []

    /// True while the solo player is paused (jonzey231/AerioTV-Android#148).
    /// Suppresses the auto-hide like a pin, but an explicit dismiss
    /// (hideNow) still works, so Back keeps its normal ladder.
    private(set) var pausedHold = false

    func setPausedHold(_ paused: Bool) {
        guard pausedHold != paused else { return }
        pausedHold = paused
        if paused {
            hideTask?.cancel()
            hideTask = nil
            if !isVisible {
                lastReason = "paused"
                withAnimation(.easeInOut(duration: 0.25)) { isVisible = true }
            }
            debugLog("[MV-Chrome] visible=true reason=paused (held until resume)")
        } else {
            debugLog("[MV-Chrome] resume: auto-hide restarted isVisible=\(isVisible)")
            if isVisible { scheduleHide() }
        }
    }

    /// Cancellable auto-hide task for the full chrome.
    private var hideTask: Task<Void, Never>?

    /// Cancellable auto-hide task for the focus indicator.
    private var focusHideTask: Task<Void, Never>?

    /// Monotonic timestamp of the most-recent `reportInteraction()`
    /// call that actually rescheduled the hide task. Used to coalesce
    /// high-frequency events: D-pad sweep on tvOS can fire Button
    /// actions 20+ times per second, and each `Task` cancel+create
    /// does a few allocations + a MainActor hop. Since the hide
    /// deadline is 5s out, a reschedule in the first 500ms after
    /// a previous reschedule is redundant, the user still has
    /// 4.5s of visible chrome either way.
    private var lastRescheduleAt: ContinuousClock.Instant?

    /// Delay before the FOCUS INDICATOR fades. Separate from the chrome
    /// fade below: the tile ring is navigation feedback, not controls.
    private static let fadeDelayNs: UInt64 = 5_000_000_000

    /// Delay before the chrome auto-hide fires after the last user
    /// action. One shared constant (`playerChromeFadeSeconds`) across
    /// both tvOS chromes.
    private static var chromeFadeSeconds: Double { playerChromeFadeSeconds }

    /// Immediately dismiss the chrome without waiting out the 5s fade
    /// (Back with chrome visible, solo sessions - Logan 2026-08-26).
    /// A pinned chrome (Options panel open, connection issue) refuses:
    /// the pin owners' visibility guarantee outranks the gesture, and
    /// the Back ladder handles those states earlier anyway.
    /// Explicit-dismiss timestamp: `reportInteraction()` within 300ms of
    /// a `hideNow()` is ignored, because the SAME tap that hit the
    /// dismiss catcher also fires the container's simultaneous
    /// show-gesture, and their order is undefined - without the window
    /// the dismiss could instantly re-show.
    private var lastHideNowAt: ContinuousClock.Instant?

    /// Why the chrome (and the info card that rides on it) last changed
    /// visibility; read by the `[MV-Chrome] chrome+info` log line.
    private(set) var lastReason: String = "tap"

    func hideNow() {
        guard !isPinned else { return }
        lastReason = "tap"
        hideTask?.cancel()
        hideTask = nil
        lastRescheduleAt = nil
        lastHideNowAt = ContinuousClock.now
        if isVisible {
            withAnimation(.easeInOut(duration: 0.2)) { isVisible = false }
        }
    }

    /// Reveal chrome + reset the 5s timer. Safe to call as often as
    /// wanted, the cancel+reschedule loop is the whole point, but
    /// the 500ms coalesce guard stops D-pad/focus bursts from
    /// churning `Task` allocations.
    func reportInteraction(reason: String = "tap") {
        let now = ContinuousClock.now
        // See lastHideNowAt: the dismissing tap must not re-show.
        if let hid = lastHideNowAt, hid.duration(to: now) < .milliseconds(300) {
            return
        }
        // NO coalescing any more (Logan 2026-09-11): every user action
        // restarts the countdown from zero. The old 500ms fast path
        // dropped the reschedule, so an action arriving just after a
        // previous one left the chrome hiding up to half a second early -
        // exactly the "disappears sooner" report. A cancel + re-arm per
        // action is cheap next to the alternative being wrong.

        if !isVisible {
            lastReason = reason
            withAnimation(.easeInOut(duration: 0.25)) {
                isVisible = true
            }
        }
        // Chrome showing implies the focus indicator should be
        // visible too (the user is clearly interacting). This lets
        // tile taps / pill clicks that already call
        // `reportInteraction()` keep the focus ring alive without
        // each call site having to double-bump.
        reportFocusActivity()
        scheduleHide()
    }

    /// Extended-grace variant for surfaces whose CLOSE event is not
    /// trustworthy - the iOS overflow `Menu` skips `onDisappear` on some
    /// dismissals (caught live 2026-08-26: `setPinned(true)` at menu
    /// open, no release, every scheduleHide "SKIPPED (pinned)" for two
    /// minutes = "chrome never fades"). Instead of a pin that can leak
    /// forever, the menu grants a LONG fade delay: a fired close event
    /// restores the normal 5s, and a swallowed one self-heals when the
    /// grace expires (chrome fading under a still-open menu is harmless,
    /// the menu is its own presentation layer). Bypasses the coalesce
    /// guard so it always re-arms with the requested delay.
    func reportInteractionWithGrace(_ seconds: Double) {
        if !isVisible {
            withAnimation(.easeInOut(duration: 0.25)) { isVisible = true }
        }
        reportFocusActivity()
        scheduleHide(delaySeconds: seconds)
    }

    /// Records the reschedule timestamp and (re)arms the auto-hide task.
    /// Suppressed while pinned. Factored out so both `reportInteraction()`
    /// AND `setPinned(false)` arm the fade through the same path. The latter
    /// is the important one: releasing the pin must guarantee a fresh fade
    /// timer even when a (no-op, pinned) `reportInteraction()` just bumped
    /// `lastRescheduleAt`. Without this, the follow-up `reportInteraction()`
    /// in the panel-close path would coalesce-early-return and leave the
    /// chrome with no hide task at all (it was cancelled when the pin went
    /// on), stranding it visible forever, the "exit Switch Stream picker via
    /// Menu, chrome never fades" bug.
    private func scheduleHide(delaySeconds: Double = playerChromeFadeSeconds) {
        lastRescheduleAt = ContinuousClock.now
        hideTask?.cancel()
        // While pinned (e.g. TVOptions panel open) don't schedule the hide
        // task; chrome stays up until the pin is released by the panel-close
        // path, which calls back through here.
        guard !isPinned else {
            debugLog("[MV-Chrome] scheduleHide SKIPPED (pinned) isVisible=\(isVisible)")
            return
        }
        guard !pausedHold else {
            debugLog("[MV-Chrome] scheduleHide SKIPPED (paused) isVisible=\(isVisible)")
            return
        }
        debugLog("[MV-Chrome] scheduleHide armed (\(Int(delaySeconds))s) isVisible=\(isVisible)")
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Re-check the pin at fire time too: it may have been set during
            // the 5s sleep (the panel could open after chrome was summoned),
            // in which case skip the hide and let the panel-close path arm a
            // fresh timer.
            guard !self.isPinned else {
                debugLog("[MV-Chrome] hideTask fire SKIPPED (pinned at fire)")
                return
            }
            guard !self.pausedHold else { return }
            debugLog("[MV-Chrome] hideTask FIRED -> isVisible=false")
            self.lastReason = "timer"
            withAnimation(.easeInOut(duration: 0.4)) {
                self.isVisible = false
            }
        }
    }

    /// v1.6.12: pin chrome visibility on or off. While `pinned ==
    /// true`, `isVisible` is force-set to `true` and any in-flight
    /// hide task is cancelled (auto-hide is fully suppressed).
    /// Releasing the pin (`setPinned(false)`) arms a fresh fade timer
    /// itself via `scheduleHide()`, so the chrome reliably fades after
    /// the panel closes even if a follow-up `reportInteraction()` would
    /// coalesce away. Callers may still follow with `reportInteraction()`
    /// to also refresh the focus ring; it is a harmless no-op for the
    /// fade clock.
    func setPinned(_ pinned: Bool, reason: PinReason = .options) {
        if pinned { pinReasons.insert(reason) } else { pinReasons.remove(reason) }
        let shouldPin = !pinReasons.isEmpty
        guard isPinned != shouldPin else { return }
        debugLog("[MV-Chrome] setPinned(\(pinned) reason=\(reason)) -> isPinned=\(shouldPin) isVisible=\(isVisible)")
        isPinned = shouldPin
        if shouldPin {
            hideTask?.cancel()
            if !isVisible {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isVisible = true
                }
            }
        } else {
            // Unpinning: auto-hide was suppressed while pinned, so there is no
            // valid hide task. Arm a fresh fade now (bypassing
            // reportInteraction's coalesce guard) so the chrome reliably fades
            // after the Options panel / Switch Stream picker closes, no matter
            // which Menu/dismiss path got us here.
            scheduleHide()
        }
    }

    /// Reveal the focus indicator (tile ring / scale / shadow) and
    /// reset its own 5-second fade timer, **without** touching
    /// chrome visibility. Called on every D-pad move from the grid
    /// so the user can navigate between streams without the bottom
    /// UI sweeping in with the focus change.
    ///
    /// Chrome visibility is a separate signal, `reportInteraction()`
    /// brings chrome in; Menu/Back (`onExitCommand`) also does. This
    /// method is the minimum "the user is pointing at something"
    /// signal for focus feedback only.
    func reportFocusActivity() {
        if !focusIndicatorVisible {
            withAnimation(.easeInOut(duration: 0.18)) {
                focusIndicatorVisible = true
            }
        }
        focusHideTask?.cancel()
        focusHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.fadeDelayNs)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                self.focusIndicatorVisible = false
            }
        }
    }
}

// MARK: - Multiview Safe Area Modifier (v1.6.17)
//
// Carves out the iPhone notch / Dynamic Island / landscape speaker
// cutout so multiview tiles render INSIDE the safe area instead of
// sliding behind the hardware. iPad and tvOS get the legacy
// edge-to-edge behaviour: iPad's safe-area insets are zero in
// normal full-screen mode, and tvOS doesn't have a notch to dodge.
private struct MultiviewSafeAreaModifier: ViewModifier {
    /// tvOS mini player: the 400x225 corner frame sits against the screen's
    /// safe-area region (40pt top/trailing padding), so an unconditional
    /// `.ignoresSafeArea()` expands the player 40pt past its frame while the
    /// clip shape stays at 400x225 - shaving the edges off the video. Only
    /// bleed to the hardware edges when actually fullscreen.
    var minimized: Bool = false

    func body(content: Content) -> some View {
        #if os(iOS)
        // Phone AND iPad both bleed to the hardware edges now. The
        // phone's respect-every-edge carve-out shrank the whole video
        // frame ("zoomed out", 2026-08-26 field find): with aspect-fit
        // content the letterboxing keeps the picture clear of the
        // Dynamic Island by itself, exactly like every system video
        // app, and the chrome overlay manages its own insets.
        content.ignoresSafeArea()
        #else
        // tvOS, no notch, edge-to-edge is right for fullscreen; the corner
        // mini player must stay inside its proposed frame (see `minimized`).
        // One modifier with a dynamic edge set, NOT an if/else: a structural
        // branch here changes the SwiftUI identity of the whole player
        // subtree, so every minimize/expand tore the video views down and
        // froze playback.
        content.ignoresSafeArea(.all, edges: minimized ? [] : .all)
        #endif
    }
}

/// Tile context menu's Add Channel hand-off. A ViewModifier (not one
/// more inline .onChange on the container's chain) because that chain
/// is already at the tvOS type-checker budget - the extra closure blew
/// it. The delay lets the system menu finish dismissing first.
private struct AddSheetRequestBridge: ViewModifier {
    @ObservedObject var store: MultiviewStore
    @Binding var showAddSheet: Bool
    func body(content: Content) -> some View {
        content.onChange(of: store.addSheetRequested) { _, requested in
            guard requested else { return }
            store.addSheetRequested = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                showAddSheet = true
            }
        }
    }
}


/// Re-renders its content whenever the wrapped `PlayerProgressStore`
/// publishes. Used where a store reaches a view as a plain value (the
/// container's options panel) and the view must still track its state.
private struct ObservingProgressStore<Content: View>: View {
    @ObservedObject var store: PlayerProgressStore
    @ViewBuilder var content: (PlayerProgressStore) -> Content

    var body: some View { content(store) }
}

#if os(tvOS)
/// Move Tile press tap (tvOS). `UIApplication.aerio_sendEvent` offers each
/// press here first; while a tile is moving the handler consumes arrows,
/// Select and Menu (both phases) so the focus engine and the context menu
/// never see them.
@MainActor
enum MultiviewRelocateInput {
    static var handler: ((UIPress.PressType) -> Bool)?
    private static var swallowing: Set<UIPress.PressType> = []

    /// True when the whole event was consumed.
    static func intercept(_ presses: Set<UIPress>) -> Bool {
        guard !presses.isEmpty else { return false }
        var consumed = true
        for press in presses {
            switch press.phase {
            case .began:
                if let handler, handler(press.type) {
                    swallowing.insert(press.type)
                } else {
                    consumed = false
                }
            case .ended, .cancelled:
                if swallowing.remove(press.type) == nil { consumed = false }
            default:
                if !swallowing.contains(press.type) { consumed = false }
            }
        }
        return consumed
    }
}
#endif


// MARK: - Half-folded player (iPhone Duo tabletop)

/// The order the half-folded player's Guide panel lists channels in: the
/// Live TV list as it was last filtered (active group and sort). Plain
/// storage, written by ChannelListView, never published.
enum PlayerGuideOrder {
    nonisolated(unsafe) static var ids: [String] = []
}

#if os(iOS)
/// The fold under the full-screen player while the device is partially
/// folded with a horizontal fold: the occlusion reserved region, in the
/// player container's coordinates.
struct HalfFoldGeometry: Equatable {
    nonisolated(unsafe) private static var lastRegionSignature = ""
    let foldTop: CGFloat
    let foldBottom: CGFloat
    let height: CGFloat

    /// The fold as the system reports it: an active `.division` reserved
    /// region (the HIG's folding region, "where an element should divide
    /// into two separate regions") that runs across the container in its
    /// middle band, so a horizontal fold. An `.occlusion` region of that
    /// shape counts too. nil for anything else (flat, closed, a vertical
    /// fold, the camera).
    static func from(_ proxy: GeometryProxy) -> HalfFoldGeometry? {
        guard #available(iOS 27.1, *) else { return nil }
        let size = proxy.size
        guard size.width > 0, size.height > 0 else { return nil }
        let division = proxy.reservedRegions(kind: .division, options: .includeInactive)
        let occlusion = proxy.reservedRegions(kind: .occlusion, options: .includeInactive)
        // Logged once per change so the system's fold shape is on record.
        func describe(_ rs: [ReservedRegion]) -> String {
            rs.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))\($0.isActive ? "" : " inactive")" }
                .joined(separator: "; ")
        }
        let signature = "division [\(describe(division))] occlusion [\(describe(occlusion))] in \(Int(size.width))x\(Int(size.height))"
        if signature != lastRegionSignature {
            lastRegionSignature = signature
            debugLog("[HALFFOLD] reserved regions: \(signature)")
        }
        for region in division + occlusion where region.isActive {
            let f = region.frame
            if f.width >= size.width * 0.8, f.height < size.height * 0.3,
               f.minY > size.height * 0.2, f.maxY < size.height * 0.8 {
                return HalfFoldGeometry(foldTop: f.minY, foldBottom: f.maxY, height: size.height)
            }
        }
        return nil
    }
}

@MainActor
final class HalfFoldPlayerState: ObservableObject {
    static let shared = HalfFoldPlayerState()
    @Published private(set) var geometry: HalfFoldGeometry?

    func update(_ g: HalfFoldGeometry?) {
        guard g != geometry else { return }
        if (g == nil) != (geometry == nil) {
            debugLog("[HALFFOLD] \(g == nil ? "flat or closed" : "half folded") "
                     + (g.map { "fold=\(Int($0.foldTop))-\(Int($0.foldBottom)) of \(Int($0.height))" } ?? ""))
        }
        geometry = g
    }
}
#endif


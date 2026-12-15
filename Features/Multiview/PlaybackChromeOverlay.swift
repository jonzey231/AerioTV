import SwiftUI

/// Playback chrome for the unified `MultiviewContainerView`, the
/// parts of the UI that sit *on top* of the tile grid (top bar on
/// iOS, bottom pills on tvOS). Branches on `tiles.count == 1` so
/// the N=1 case gets PlayerView-style top chrome while N>1 relies
/// on the existing `MultiviewTransportBar` docked below.
///
/// Phase C.4 scope, minimum-viable overlay:
/// - iOS N=1: top bar with Close (×) on the right and `+` next to
///   it. Title shown between them. No AirPlay / overflow / scrubber
///   yet, those are a Phase C.6 port of `PlayerView`'s rich chrome.
/// - tvOS N=1: a single `+` pill at bottom-center. Options pill +
///   full per-tile controls come in Phase C.6.
/// - N>1 on either platform: the overlay renders nothing; the
///   existing `MultiviewTransportBar` handles tile count + `+` + `×`.
///
/// Chrome auto-fade is honoured via the injected `MultiviewChromeState`
/// same environment object the transport bar reads, so the top
/// bar fades in/out together with the bottom bar when the user goes
/// idle.
///
/// Focus-halo discipline: every tvOS button uses
/// `TVNoHighlightButtonStyle` (`Components.swift:10`) which
/// suppresses the default white system halo, the ButtonStyle reads
/// `@Environment(\.isFocused)` inside its label to paint its own
/// focus ring. That was the pattern already used for PlayerView's
/// Options pill; adopting it verbatim here avoids the regression
/// we hit in an earlier iteration where the tvOS focus halo fought
/// with our custom chrome.
/// Re-renders only its own subtree when the given progress store
/// publishes, so a transport control can follow the audio tile's
/// position / length / paused state without going through
/// MultiviewStore (which does not republish the nested store).
/// GH #93 follow-up 2026-10-12: the first attempt subscribed with
/// .onReceive to a publisher built inside body; every render made a new
/// publisher, SwiftUI resubscribed, @Published replayed its current value
/// on subscribe, the handler bumped a @State counter, which re-rendered,
/// which resubscribed: a main-thread render loop (9 s lag, playback never
/// started). Observation here is plain @ObservedObject, no writes back.
struct ProgressStoreReader<Content: View>: View {
    @ObservedObject var progress: PlayerProgressStore
    let content: (PlayerProgressStore) -> Content
    var body: some View { content(progress) }
}

struct PlaybackChromeOverlay: View {
    /// Live Rewind engine state (iOS unified chrome): drives the band
    /// swap; its 0.5s window publisher paces position re-render.
    @ObservedObject private var liveRewindIOS = LiveRewindEngine.shared
    @ObservedObject var store: MultiviewStore

    /// Bound from the container. Tapping `+` flips this to `true` so
    /// the container's `.sheet` / `.fullScreenCover` presents the
    /// channel picker. Keeping the sheet state on the container
    /// (instead of here) means the add-sheet survives even if the
    /// chrome overlay itself unmounts for any reason.
    @Binding var showAddSheet: Bool

    /// Bound from the container. `true` while the tvOS Options panel
    /// is showing. Kept on the container (not here) so the panel's
    /// dismiss path in the container's `.onExitCommand` can reach
    /// it, and so the panel's sleep-timer / stream-info bindings
    /// (which are also container-owned @State) live next to the
    /// presentation flag.
    @Binding var showTVOptions: Bool

    /// Sleep-timer + stream-info state bound from the container.
    /// The iOS overflow menu (added in this phase) needs to read and
    /// write both. Declared here as bindings so the container remains
    /// the single source of truth, same rationale as `showTVOptions`.
    @Binding var sleepTimerEnd: Date?
    @Binding var showStreamInfo: Bool

    /// Bound from the container. Tapping the iOS Record button flips
    /// this true; container presents `RecordProgramSheet` via
    /// `.sheet`, matches the pattern used for `showAddSheet`.
    @Binding var showRecordSheet: Bool

    /// Bound from the container. The iOS overflow menu's "Switch Stream"
    /// row flips this true; the container presents `SwitchStreamView`.
    /// Only wired on the iOS (overflow-menu) path; on tvOS the Options
    /// panel drives its own copy in the container.
    @Binding var showSwitchStream: Bool

    /// iPhone Duo half folded (tabletop): the same controls laid out in the
    /// panel under the fold, always visible (no auto-hide), no scrims, and
    /// `panelInfo` (the program info card) under the top row.
    var panelMode: Bool = false
    var panelInfo: AnyView? = nil

    /// Drives the 5-second auto-fade of chrome. Container owns it;
    /// we read `isVisible` to gate opacity + hit-testing, and call
    /// `reportInteraction()` on every button action to bump the
    /// timer.
    @EnvironmentObject private var chromeState: MultiviewChromeState

    /// Issue #38: reflects whether the player is currently forcing
    /// landscape, so the fullscreen button shows the correct icon. Synced
    /// from `AppOrientationLock` on appear so it stays right when the
    /// chrome is re-created for a new player session.
    @State private var forcedLandscape = false

    #if os(iOS)
    /// GH #33: gates the cast button on device availability. The session
    /// lifecycle itself (local teardown + remote cover) is HomeView's job.
    @ObservedObject private var castController = AerioCastController.shared
    /// GH #33 companion remote: gates the "Control a TV" button on mDNS
    /// discovery of an open AerioTV Android TV app.
    @ObservedObject private var companionClient = CompanionClient.shared
    @State private var showOutputPicker = false

    /// Task #225 section gates for the unified output picker; the same
    /// conditions the three separate buttons used (see the button site).
    private var castPickerCastGate: Bool {
        // P2: the local cast HLS proxy serves ANY raw stream URL; the
        // codec gate happens at load time inside the proxy, so the only
        // structural requirement left is having a stream URL at all.
        castController.state != .unavailable
            && store.tiles.first?.streamURL != nil
    }
    private var castPickerAirPlayGate: Bool {
        store.sessionEngine.isAVPlayer
    }
    private var castPickerCompanionGate: Bool {
        guard !companionClient.devices.isEmpty,
              let tile = store.tiles.first else { return false }
        return CompanionClient.androidChannelID(for: tile.item) != nil
    }
    #endif

    // v1.6.15: removed `verticalSizeClass` + `isiPhonePortrait`,
    // they only existed to switch between the inline title layout
    // (iPad / iPhone landscape) and the three-line title row
    // (iPhone portrait), both of which are now gone. Channel info
    // lives in `ChannelInfoBanner` (HomeView) instead.

    var body: some View {
        // This overlay ONLY renders the iOS top bar at N=1. tvOS
        // chrome (Options pill + Add pill + live progress band) is
        // mounted inline inside `MultiviewContainerView`'s VStack
        // so the focus engine can route D-pad-down from the tile to
        // the pills, a ZStack overlay doesn't give tvOS the
        // spatial separation it needs. See `PlaybackBottomChrome_tvOS`
        // in this file.
        #if !os(tvOS)
        if store.tiles.count == 1 {
            ZStack {
                // Audio-Only foreground cover. Drawn BEHIND the top
                // chrome so Close / Overflow / + remain tappable, the
                // user needs access to the overflow menu to exit
                // Audio-Only mode. Nothing renders unless the audio
                // tile has its `isAudioOnly` flag set, so the default
                // video-playing case pays zero overhead.
                if let audio = store.audioProgressStore {
                    AudioOnlyForegroundOverlay(
                        progressStore: audio,
                        title: soleTileTitle
                    )
                }
                // Half folded: always visible in the panel under the fold.
                let shown = panelMode || chromeState.isVisible
                soleTileChrome_iOS
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .animation(.easeInOut(duration: 0.25), value: shown)
                    .accessibilityHidden(!shown)
            }
            // v1.6.18: explicitly bypass the parent's safe-area
            // handling. v1.6.17's iPhone-only multiview safe-area
            // carve-out (HomeView's `iOSMultiviewWrapper` dropped
            // the outer `.ignoresSafeArea()` for iPhone) caused this
            // overlay to start at safe-area-top, after which the
            // `dynamicTopInset` formula's own `windowInset + 12`
            // double-counted the Dynamic Island clearance and
            // pushed the Close / Overflow / + buttons too far down
            // in iPhone portrait. Anchoring this overlay at the
            // literal screen top restores the absolute positioning
            // the formula was designed around, chrome y =
            // dynamicTopInset (~71pt on Pro Max portrait), which
            // hugs the Dynamic Island instead of floating ~130pt
            // below it. Landscape was already fine because
            // dynamicTopInset bottoms out at 20pt there.
            .ignoresSafeArea(edges: panelMode ? [] : .top)
        }
        #else
        EmptyView()
        #endif
        // N > 1 on either platform: transport bar handles chrome,
        // nothing rendered here.
    }

    /// Title of the sole tile (or empty). v1.6.15: no longer used by
    /// the chrome bar (the new `ChannelInfoBanner` in HomeView
    /// covers that), but still consumed by the Audio-Only
    /// foreground overlay, Audio-Only is a fullscreen "no video"
    /// curtain that needs its own readout of which channel is
    /// muted-to-audio.
    private var soleTileTitle: String {
        store.tiles.first?.item.name ?? ""
    }

    #if !os(tvOS)
    /// Dynamic top inset for the N=1 chrome. Adapts to the device in
    /// real time, no hardcoded "iPhone Pro Max needs X pt" branching,
    /// no guessing based on user-agent. Every iPhone, iPad, and Mac
    /// Catalyst layout falls out of the public safe-area / status-bar
    /// APIs. See the comment at the `.padding(.top, dynamicTopInset)`
    /// call site for the full reasoning.
    private var dynamicTopInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first

        // Window safe area inset. `.first { $0.isKeyWindow }` can return
        // nil mid-transition, so we fall back to any window of the scene.
        let windowInset: CGFloat = {
            guard let scene else { return 0 }
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                return key.safeAreaInsets.top
            }
            return scene.windows.first?.safeAreaInsets.top ?? 0
        }()

        // Status-bar frame height, an independent measurement that iOS
        // updates alongside layout changes (orientation, status-bar
        // hiding, etc.). Identical to `windowInset` in most cases, but
        // picks up scenarios where the latter was zeroed by an ancestor
        // `.ignoresSafeArea()`.
        let statusBarHeight = scene?.statusBarManager?.statusBarFrame.height ?? 0

        // Per-orientation floor. In landscape on iPhone the reported
        // inset is usually 0 (no status bar; side notch doesn't affect
        // the top edge), so the 48pt floor we used to apply universally
        // pushed the Close / Overflow / Add buttons noticeably lower
        // than they should sit (#22 feedback). Landscape gets a 20pt
        // floor instead, which hugs the top edge while still clearing
        // rounded-corner insets and the hardware camera cutout.
        // Portrait keeps the 48pt floor so the chrome clears a compact
        // Live Activity pill or a short status bar on non-notch phones.
        let idiomIsPhone = UIDevice.current.userInterfaceIdiom == .phone
        let isLandscapePhone: Bool = {
            guard idiomIsPhone else { return false }
            return scene?.interfaceOrientation.isLandscape ?? false
        }()
        let floor: CGFloat = isLandscapePhone ? 20 : 48

        // Take the max so we always pick up the larger of the two
        // reported values, then add a 12pt breathing constant.
        return max(max(windowInset, statusBarHeight) + 12, floor)
    }
    #endif

    // MARK: - iOS N=1 top bar

    #if !os(tvOS)
    /// iOS top bar for the N=1 case. Layout mirrors today's
    /// PlayerView top bar (Close on the left, Title centred, then
    /// overflow `⋯` and `+` on the right). AirPlay + Stream-Info
    /// overlay join in a later Phase C.6 pass.
    ///
    /// The overflow menu only mounts when we can find the audio
    /// tile's `PlayerProgressStore` via `MultiviewStore.audioProgressStore`
    /// without it we can't bind tracks / speed / PiP toggle to
    /// real state. It's typically non-nil within one frame of
    /// `MultiviewTileView.onAppear` firing, so in practice the user
    /// just sees the menu appear as the tile becomes playable.
    @ViewBuilder
    private var soleTileChrome_iOS: some View {
        VStack(spacing: 0) {
            // Button row. In iPhone portrait we deliberately drop the
            // inline title from this row and mount it on its own full-width
            // row below, otherwise the channel name + program name get
            // squeezed between Close and the Overflow/+ cluster and
            // truncate inside a ~160pt gap that can't hold them.
            HStack(alignment: .center, spacing: 12) {
                closeButton_iOS
                // v1.6.15: title removed from the chrome bar, the
                // new top-left `ChannelInfoBanner` (HomeView) shows
                // channel logo, number, name, program title, and
                // airing window in one place across iPhone, iPad,
                // and Apple TV. The chrome's centered title /
                // iPhone-portrait three-line title stack was
                // duplicating that information.
                Spacer(minLength: 0)
                // The right-hand group, measured so the channel info card
                // (HomeView ChannelInfoBanner) never runs under it.
                HStack(alignment: .center, spacing: 12) {
                #if os(iOS)
                // Issue #38: rotate-to-fullscreen, iPhone only (iPad already
                // rotates with the device).
                if UIDevice.current.userInterfaceIdiom == .phone {
                    landscapeButton_iOS
                }
                // Task #225: ONE sectioned output picker replaces the three
                // separate Cast / AirPlay / Control-a-TV buttons. The old
                // per-transport gates become section gates inside the sheet:
                // - Google Cast: devices exist AND the channel is basic-
                //   castable (Dispatcharr /proxy/ts/ source; loading a
                //   non-castable channel black-screens the receiver).
                // - AirPlay: VIDEO routes exist only on the AVPlayer engine
                //   (mpv frames never leave the GPU); mpv sessions keep the
                //   audio-only AirPlay entry in the overflow menu.
                // - AerioTV Remote: an AerioTV TV is discovered AND the
                //   playing channel's identity translates.
                // Session start/teardown stays at HomeView scope.
                if castPickerCastGate || castPickerAirPlayGate || castPickerCompanionGate {
                    Button {
                        chromeState.reportInteraction()
                        showOutputPicker = true
                    } label: {
                        ZStack {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                            Image(systemName: "airplay.video")
                                .font(.system(size: 18, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                                .foregroundStyle(.white)
                        }
                        .frame(width: 52, height: 52)
                    }
                    .accessibilityLabel("Cast or AirPlay")
                    .sheet(isPresented: $showOutputPicker) {
                        CastPickerSheet(
                            showGoogleCast: castPickerCastGate,
                            showAirPlay: castPickerAirPlayGate
                        )
                    }
                }
                #endif
                if let audio = store.audioProgressStore {
                    iPadOverflowAdapter(
                        progressStore: audio,
                        sleepTimerEnd: $sleepTimerEnd,
                        showStreamInfo: $showStreamInfo,
                        canRecord: canRecordCurrentProgram_iOS,
                        onRecord: {
                            chromeState.reportInteraction()
                            showRecordSheet = true
                        },
                        onSwitchStream: canSwitchStreamForAudioTile ? {
                            chromeState.reportInteraction()
                            debugLog("[SwitchStream] menu tap (iPad overflow); presenting sheet")
                            showSwitchStream = true
                        } : nil,
                        versionOptions: store.vodSoloTile != nil ? store.vodVersionOptions : [],
                        currentVersionOptionID: store.vodCurrentVersionID,
                        onSelectVersion: store.vodSoloTile == nil ? nil : { store.switchVODVersion($0) },
                        isVODSession: store.vodSoloTile != nil || store.catchupTile != nil,
                        // Pin the chrome up while the overflow menu (and
                        // its sub-menus) is open; release + restart the
                        // fade clock on dismiss. Without this the 5s
                        // timer could hide the chrome (and the menu's
                        // anchor) out from under the open menu.
                        // NO pin here: SwiftUI Menu's onDisappear is
                        // unreliable (a swallowed close leaked the pin
                        // for two minutes, field-caught 2026-08-26).
                        // A 30s fade grace self-heals instead; a close
                        // that DOES fire restores the normal 5s.
                        onMenuOpen: { chromeState.reportInteractionWithGrace(30) },
                        onMenuClose: { chromeState.reportInteraction() },
                        onRadioMode: RadioModeSession.canEnterFromPlayer
                            ? { RadioModeSession.shared.enterFromPlayer() } : nil
                    )
                }
                // The "+" stays while one channel plays (Logan 2026-10-11);
                // only the in-Multiview chrome dropped its add and layout
                // buttons, which the tile menu covers.
                addButton_iOS
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .global).minX
                } action: { minX in
                    PlayerTopRowLayout.shared.noteTrailingGroup(minX: minX)
                }
                .onDisappear { PlayerTopRowLayout.shared.noteTrailingGroup(minX: 0) }
            }
            .padding(.horizontal, 16)
            // Dynamic top inset, not a hardcoded constant, and not a
            // device-specific bump. We read the two public signals iOS
            // exposes for "how far down the chrome should start":
            //
            //   • window.safeAreaInsets.top  → reflects notch / Dynamic
            //     Island cutout on iPhone Pro devices (~59pt) and the
            //     status-bar height on iPad (~24pt) / old iPhones (~20pt)
            //   • statusBarManager.statusBarFrame.height → usually matches
            //     the above but picks up some layouts where safeAreaInsets
            //     is zeroed (e.g., inside an ancestor using
            //     `.ignoresSafeArea()`, which is exactly our situation,
            //     the container zeroes the safe area for its children)
            //
            // The max of the two is "what iOS thinks the top is right
            // now." We add a small constant (12pt) for breathing room
            // and floor at 48pt so the chrome never looks cramped on
            // devices that report abnormally small insets (iPad
            // landscape, older home-button iPhones). No device model
            // probing, no manual bumps per form factor.
            .padding(.top, panelMode ? 8 : dynamicTopInset)

            if panelMode, let panelInfo {
                panelInfo
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }

            // v1.6.15: removed the iPhone-portrait three-line title
            // stack (channel name / program / time range). The new
            // `ChannelInfoBanner` (HomeView) renders this as a
            // single top-left HUD on every form factor.

            Spacer(minLength: 0)
            // Engine badge moved into the trailing stream readout of the
            // top bar (Logan 2026-10-04), next to resolution and frame rate.
            // Catch-up rides the VOD transport (Logan 2026-09-05: no seek
            // controls in catch-up): the pipeline pins durationMs to the
            // programme length and routes seekAction through the window
            // re-tune, so the drag-to-seek bar and skips work as they are.
            // Stream readout on the transport row like the tvOS band
            // (Logan 2026-10-04): pipeline bottom left, format bottom
            // right, level with the 44 pt transport buttons.
            // Labelled Record button: the overflow menu alone left recording
            // hard to find. It sits down here because the top row has no room
            // left on a narrow phone.
            if !panelMode, store.vodSoloTile == nil, store.catchupTile == nil,
               canRecordCurrentProgram_iOS,
               ChannelStore.shared.activeServer?.dispatcharrCanManageDVR ?? true {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        chromeState.reportInteraction()
                        showRecordSheet = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "record.circle").foregroundStyle(.red)
                            Text("Record").foregroundStyle(.white)
                        }
                        .scaledFont(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Record what's airing on this channel")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
            if store.vodSoloTile != nil || store.catchupTile != nil {
                VStack(spacing: 8) {
                    streamReadout_iOS(asRow: true)
                    VODTransportBar_iOS(store: store)
                        .overlay(alignment: .bottom) { streamReadout_iOS(asRow: false) }
                }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
            } else if liveRewindIOS.buffering {
                VStack(spacing: 8) {
                    streamReadout_iOS(asRow: true)
                    RewindTransportBar_iOS(store: store)
                        .overlay(alignment: .bottom) { streamReadout_iOS(asRow: false) }
                }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
            } else {
                // No rewind window (Live Rewind off, or a live path
                // without a seekable window): the row still renders,
                // matching Android, with the skips disabled individually
                // instead of the row disappearing (Logan 2026-11-02: all
                // player controls visible regardless of engine or format).
                VStack(spacing: 8) {
                    streamReadout_iOS(asRow: true)
                    liveProgressBand
                    LiveNoWindowTransport_iOS(progress: store.audioProgressStore)
                        .overlay(alignment: .bottom) { streamReadout_iOS(asRow: false) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .background(
            // Top gradient matches the rest of the app's in-player
            // chrome: solid black at the top fading to transparent
            // below, so controls stay legible over video content.
            LinearGradient(
                colors: [Color.black.opacity(panelMode ? 0 : 0.65), Color.clear],
                startPoint: .top, endPoint: .bottom
            )
            .frame(maxHeight: 140)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false),
            alignment: .top
        )
        // Bottom gradient for the live-progress band readability.
        // Independent from the top gradient so the middle of the
        // video stays untinted.
        .background(
            LinearGradient(
                colors: [Color.clear, Color.black.opacity(panelMode ? 0 : 0.55)],
                startPoint: .top, endPoint: .bottom
            )
            .frame(maxHeight: 110)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false),
            alignment: .bottom
        )
        #if os(iOS)
        // Keep the fullscreen-toggle icon correct when the chrome is
        // (re)created for a new player session.
        .onAppear { forcedLandscape = AppOrientationLock.isForcingLandscape }
        #endif
    }

    #if os(iOS)
    /// Phone landscape reports a compact vertical size class; iPad and
    /// phone portrait report regular.
    @Environment(\.verticalSizeClass) private var verticalSizeClass_iOS

    /// Same sources and strings as the tvOS band: the engine label from
    /// `store.tileEngines` (only while an AVPlayer engine toggle is on)
    /// and `TVVideoFormatBadge` on the audio tile's progress store.
    /// Scaled per device (iPad 16, phone 12). iPad and phone landscape
    /// lay it over the transport row (`asRow: false`); phone portrait has
    /// no room beside the transport buttons, so it gets its own row above
    /// the transport (`asRow: true`), matching the Android phone chrome,
    /// which shows the badges in both orientations (Logan 2026-11-04: the
    /// pills were missing in iPhone portrait).
    @ViewBuilder
    private func streamReadout_iOS(asRow: Bool) -> some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let overlayLayout = isPad || verticalSizeClass_iOS == .compact
        if asRow != overlayLayout {
            let size: CGFloat = isPad ? 16 : 12
            HStack(spacing: 12) {
                if (PlaybackFeatureFlags.avPlayerForHLS || PlaybackFeatureFlags.avPlayerRemuxTS),
                   let audioID = store.audioTileID,
                   let engine = store.tileEngines[audioID] {
                    Text(engine)
                        .scaledFont(.system(size: size, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, size * 16 / 18)
                        .padding(.vertical, size * 10 / 18)
                        .background(.ultraThinMaterial, in: Capsule())
                        .accessibilityLabel("Playback pipeline \(engine)")
                }
                Spacer(minLength: 0)
                if let audioStore = store.audioProgressStore {
                    TVVideoFormatBadge(progress: audioStore, fontSize: size)
                }
            }
            .frame(height: asRow ? nil : 44)
            .allowsHitTesting(false)
        }
    }
    #endif

    private var closeButton_iOS: some View {
        Button {
            chromeState.reportInteraction()
            #if os(iOS)
            // Issue #38: closing the player must return to the natural
            // orientation. The container's `.onDisappear` is unreliable
            // here (HomeView keeps the container mounted for the mini-
            // player, so it never fires on Close), and `exit()` also runs
            // on channel changes where landscape should persist, so release
            // explicitly at the close action.
            AppOrientationLock.release(reason: "X")
            #endif
            PlayerSession.shared.stop()
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                Image(systemName: "xmark")
                    .font(.system(size: 20, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                    .foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close player")
        .accessibilityHint("Stop playback and return to the guide")
    }

    // v1.6.15: title helpers removed (`titleLabel_iOS`,
    // `titleInlineLabel_iOS`, `titleStack_iPhonePortrait`,
    // `soleTileTitle`). The new top-left `ChannelInfoBanner`
    // (HomeView) is the single source of truth for "what am I
    // watching" across iPhone, iPad, and Apple TV.

    private var addButton_iOS: some View {
        Button {
            chromeState.reportInteraction()
            showAddSheet = true
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                    .foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add stream")
        .accessibilityHint("Pick another channel to watch alongside this one")
    }

    #if os(iOS)
    /// Issue #38: rotate the player into landscape fullscreen on demand,
    /// even when the device is rotation-locked to portrait. iPhone-only
    /// (iPad already rotates freely). Same 52x52 round pill as Close / +.
    private var landscapeButton_iOS: some View {
        Button {
            chromeState.reportInteraction()
            // GH #99: toggle from the lock itself, not this view's copy.
            // The @State survived a release made elsewhere (exit paths),
            // so the next tap "re-released" instead of rotating.
            let next = !AppOrientationLock.isForcingLandscape
            AppOrientationLock.apply(landscape: next, reason: "rotate button")
            forcedLandscape = AppOrientationLock.isForcingLandscape
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                Image(systemName: forcedLandscape
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 19, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                    .foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(forcedLandscape ? "Exit fullscreen" : "Rotate to fullscreen")
        .accessibilityHint(forcedLandscape ? "Return to portrait" : "Rotate the video into landscape fullscreen")
    }
    #endif

    /// Record button in the iOS top chrome, same 52×52 round pill
    /// as Close / `+` / AirPlay, with a red record-dot icon to
    /// match the system recording vocabulary. Tapping presents
    /// `RecordProgramSheet` for the audio tile's current program,
    /// saving the user a trip back to the guide + long-press.
    /// True when the audio tile has live EPG data so recording the
    /// currently-playing program is meaningful. Gates the iOS
    /// Record pill availability. v1.6.8 (B1 Phase 1): no longer
    /// gates on EPG, Dispatcharr playlists don't populate
    /// `currentProgram` at load time, so the prior gate hid the
    /// pill permanently. We only need a stream URL to record;
    /// `RecordProgramSheet` handles the missing-EPG case by
    /// falling back to a generic title + default 60-minute
    /// duration the user can override.
    private var canRecordCurrentProgram_iOS: Bool {
        guard let audioID = store.audioTileID,
              let audio = store.tiles.first(where: { $0.id == audioID })
        else { return false }
        return audio.item.streamURL != nil
    }

    /// Whether the audio tile's channel can Switch Stream: a Dispatcharr
    /// channel (has both the integer pk and the proxy uuid) on a Direct
    /// Connect admin server. Gates the iOS overflow-menu "Switch Stream"
    /// row; nil-or-closure is decided from this at the call site.
    private var canSwitchStreamForAudioTile: Bool {
        guard let audioID = store.audioTileID,
              let audio = store.tiles.first(where: { $0.id == audioID }),
              audio.item.dispatcharrChannelID != nil,
              let uuid = audio.item.uuid, !uuid.isEmpty
        else { return false }
        return ChannelStore.shared.activeServer?.dispatcharrCanSwitchStream ?? false
    }

    #endif

    // MARK: - Live program progress band

    /// Program-name + progress-bar + time-remaining strip, ported
    /// from `PlayerView.liveProgressSection` (`PlayerView.swift:953-1007`).
    /// Reads program metadata off the sole tile's
    /// `ChannelDisplayItem`. Renders nothing when the current
    /// program isn't known (no `currentProgramStart` / `End`),
    /// which keeps the chrome clean at boot and for channels
    /// without EPG data.
    ///
    /// Non-focusable, it's informational. Hardware Play/Pause on
    /// tvOS, on-screen toggle on iOS still drives the Coordinator's
    /// `togglePauseAction`; the band is purely display.
    @ViewBuilder
    private var liveProgressBand: some View {
        if let tile = store.tiles.first,
           let start = tile.item.currentProgramStart,
           let end = tile.item.currentProgramEnd {
            let now = Date()
            let total = end.timeIntervalSince(start)
            let elapsed = now.timeIntervalSince(start)
            let fraction = total > 0 ? min(1, max(0, elapsed / total)) : 0
            let remaining = max(0, end.timeIntervalSince(now))
            let mins = Int(remaining / 60)
            let remainingText = mins > 0 ? "\(mins) min remaining" : "Ending soon"
            let programName = tile.item.currentProgram ?? ""

            VStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white.opacity(0.2))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * fraction)
                    }
                }
                .frame(height: 6)

                HStack {
                    if !programName.isEmpty {
                        Text(programName)
                            #if os(tvOS)
                            .scaledFont(.system(size: 18, weight: .medium))
                            #else
                            .scaledFont(.system(size: 12, weight: .medium))
                            #endif
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(remainingText)
                        #if os(tvOS)
                        .scaledFont(.system(size: 18, weight: .medium))
                        #else
                        .scaledFont(.system(size: 12, weight: .medium))
                        #endif
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                programName.isEmpty
                    ? "\(remainingText)"
                    : "\(programName), \(remainingText)"
            )
        }
    }
}

// MARK: - Live Rewind transport (iOS unified chrome)

#if !os(tvOS)
/// Live Rewind transport for the iOS unified chrome (locked layout):
/// draggable timeline over [buffer tail .. live edge]; under it the
/// remaining time LEFT and LIVE / behind-live countdown RIGHT;
/// centered skip/pause controls with the Go Live pill on the right
/// while rewound. Actions dispatch through the sole tile's
/// PlayerProgressStore closures into the coordinator's re-tune branch.
/// VOD transport for the iOS unified chrome: the rewind bar's layout
/// over the title's full duration (drag-to-seek timeline, elapsed /
/// total clock, 30s skips, play-pause). Solo-VOD sessions only.
struct VODTransportBar_iOS: View {
    @ObservedObject var store: MultiviewStore
    // Skip Intervals setting; held here so a change re-renders the glyphs.
    @AppStorage(SkipIntervals.backKey) private var skipBackSeconds = SkipIntervals.defaultBack
    @AppStorage(SkipIntervals.forwardKey) private var skipForwardSeconds = SkipIntervals.defaultForward
    @State private var dragFraction: CGFloat? = nil
    @State private var settleTask: Task<Void, Never>? = nil

    var body: some View {
        if let ps = store.audioProgressStore {
            ProgressStoreReader(progress: ps) { bar($0) }
        }
    }

    private func bar(_ ps: PlayerProgressStore) -> some View {
        let duration = Int64(max(Int32(1), ps.durationMs))
        let posMs = Int64(ps.currentMs)
        let current = min(posMs, duration)
        let fraction = dragFraction ?? CGFloat(Double(current) / Double(duration))
        let isPaused = ps.isPaused

        return VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Color.accentColor)
                        .frame(width: geo.size.width * max(0, min(1, fraction)))
                    Circle()
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                        .offset(x: geo.size.width * max(0, min(1, fraction)) - 7)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            settleTask?.cancel()
                            dragFraction = max(0, min(1, v.location.x / geo.size.width))
                        }
                        .onEnded { v in
                            let f = max(0, min(1, v.location.x / geo.size.width))
                            let target = Int32(Double(duration) * Double(f))
                            store.audioProgressStore?.seekAction?(target)
                            // Hold the bar at the released spot until playback
                            // actually lands near it. Dropping dragFraction
                            // immediately rubber-banded the thumb back to the
                            // stale pre-seek position for the seconds the MKV
                            // remuxer spends reopening at the new offset, then
                            // jumped it forward (tester 2026-08-31, iPad).
                            settleTask?.cancel()
                            settleTask = Task { @MainActor in
                                for _ in 0..<188 {  // ~15s backstop at 80ms
                                    if Task.isCancelled { return }
                                    let cur = store.audioProgressStore?.currentMs ?? 0
                                    if abs(Int64(cur) - Int64(target)) < 4_000 { break }
                                    try? await Task.sleep(nanoseconds: 80_000_000)
                                }
                                guard !Task.isCancelled else { return }
                                dragFraction = nil
                            }
                        }
                )
                .padding(.vertical, -12)
            }
            .frame(height: 14)

            HStack {
                Text(Self.clock(Int32(clamping: dragFraction.map { Int64(Double(duration) * Double($0)) } ?? current)))
                    .scaledFont(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .monospacedDigit()
                Spacer()
                Text(Self.clock(Int32(clamping: duration)))
                    .scaledFont(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .monospacedDigit()
            }

            HStack(spacing: 26) {
                vodButton(SkipIntervals.backSymbol(skipBackSeconds)) {
                    if let ps = store.audioProgressStore {
                        ps.seekAction?(max(0, ps.currentMs - SkipIntervals.backMs))
                    }
                }
                .accessibilityLabel(SkipIntervals.backLabel(skipBackSeconds))
                vodButton(isPaused ? "play.fill" : "pause.fill") {
                    store.audioProgressStore?.userTogglePause()
                }
                vodButton(SkipIntervals.forwardSymbol(skipForwardSeconds)) {
                    if let ps = store.audioProgressStore {
                        ps.seekAction?(min(Int32(clamping: duration), ps.currentMs + SkipIntervals.forwardMs))
                    }
                }
                .accessibilityLabel(SkipIntervals.forwardLabel(skipForwardSeconds))
            }
            .padding(.top, 2)
        }
    }

    private func vodButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.black.opacity(0.55), in: Circle())
        }
    }

    private static func clock(_ ms: Int32) -> String {
        let total = Int(ms) / 1000
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct RewindTransportBar_iOS: View {
    @ObservedObject var store: MultiviewStore
    @ObservedObject private var liveRewind = LiveRewindEngine.shared
    // Skip Intervals setting; held here so a change re-renders the glyphs.
    @AppStorage(SkipIntervals.backKey) private var skipBackSeconds = SkipIntervals.defaultBack
    @AppStorage(SkipIntervals.forwardKey) private var skipForwardSeconds = SkipIntervals.defaultForward
    @State private var dragFraction: CGFloat? = nil
    @State private var goLiveWidth: CGFloat = 0

    var body: some View {
        let window = max(Int64(1), liveRewind.headWallMs - liveRewind.tailWallMs)
        let posMs = Int64(store.audioProgressStore?.currentMs ?? 0)
        let current = liveRewind.timeshifting ? min(posMs, window) : window
        let fraction = dragFraction ?? CGFloat(Double(current) / Double(window))
        let behindMs = window - current
        let isPaused = store.audioProgressStore?.isPaused ?? false

        VStack(spacing: 6) {
            // Timeline: tap/drag to scrub anywhere in the window.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Color.accentColor)
                        .frame(width: geo.size.width * max(0, min(1, fraction)))
                    Circle()
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                        .offset(x: geo.size.width * max(0, min(1, fraction)) - 7)
                }
                // The player surface owns competing drag gestures (the
                // swipe-up/down channel flip most notably), which were
                // swallowing the scrub drag. High priority makes the
                // timeline win while a finger is ON it, and the padded
                // contentShape gives the thumb a real touch target.
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            dragFraction = max(0, min(1, v.location.x / geo.size.width))
                        }
                        .onEnded { v in
                            let f = max(0, min(1, v.location.x / geo.size.width))
                            dragFraction = nil
                            store.audioProgressStore?.seekAction?(Int32(Double(window) * Double(f)))
                        }
                )
                .padding(.vertical, -12)
            }
            .frame(height: 14)

            // Status line: remaining LEFT, LIVE / behind RIGHT.
            HStack {
                if let end = store.tiles.first?.item.currentProgramEnd {
                    let wall = liveRewind.tailWallMs + current
                    let rem = max(0, Int64(end.timeIntervalSince1970 * 1000) - wall)
                    let mins = Int(rem / 60_000)
                    Text(mins >= 60 ? "\(mins / 60) h \(mins % 60) min remaining"
                         : (mins > 0 ? "\(mins) min remaining" : "Ending soon"))
                        .scaledFont(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                HStack(spacing: 4) {
                    if !(liveRewind.timeshifting && behindMs > 5_000) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                    }
                    Text(liveRewind.timeshifting && behindMs > 5_000
                         ? String(format: "-%d:%02d", behindMs / 60_000, (behindMs / 1000) % 60)
                         : "LIVE")
                        .scaledFont(.system(size: 12, weight: .bold))
                        .foregroundStyle(liveRewind.timeshifting && behindMs > 5_000
                                         ? Color.white.opacity(0.8) : Color.white)
                        .monospacedDigit()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    store.audioProgressStore?.seekAction?(Int32(clamping: window))
                }
            }

            // Controls: centered skip/pause cluster; Go Live pill
            // anchors right without disturbing the centering.
            ZStack {
                HStack(spacing: 26) {
                    transportButton(SkipIntervals.backSymbol(skipBackSeconds)) {
                        if let ps = store.audioProgressStore {
                            ps.seekAction?(max(0, (liveRewind.timeshifting ? ps.currentMs : Int32(clamping: window)) - SkipIntervals.backMs))
                        }
                    }
                    .accessibilityLabel(SkipIntervals.backLabel(skipBackSeconds))
                    if let ps = store.audioProgressStore {
                        ProgressStoreReader(progress: ps) { p in
                            transportButton(p.isPaused ? "play.fill" : "pause.fill") {
                                p.userTogglePause()
                            }
                        }
                    } else {
                        transportButton(isPaused ? "play.fill" : "pause.fill") {}
                    }
                    transportButton(SkipIntervals.forwardSymbol(skipForwardSeconds)) {
                        if let ps = store.audioProgressStore {
                            ps.seekAction?((liveRewind.timeshifting ? ps.currentMs : Int32(clamping: window)) + SkipIntervals.forwardMs)
                        }
                    }
                    .accessibilityLabel(SkipIntervals.forwardLabel(skipForwardSeconds))
                }
                .overlay(alignment: .trailing) {
                    // Right of Forward, outside the group's layout, so
                    // Pause stays on the screen center whether or not the
                    // pill shows (Android anchors Pause on the center), and
                    // it never covers the corner badges (Logan 2026-11-03).
                    if liveRewind.timeshifting {
                        Button {
                            store.audioProgressStore?.seekAction?(Int32(clamping: window))
                        } label: {
                            Text("Go Live")
                                .scaledFont(.system(size: 12, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.accentColor, in: Capsule())
                        }
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { goLiveWidth = $0 }
                        // Trailing-aligned to Forward's trailing edge, then
                        // shifted by its own measured width plus 16 pt, so
                        // the leading edge sits 16 pt after Forward.
                        .offset(x: goLiveWidth + 16)
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func transportButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.black.opacity(0.55), in: Circle())
        }
    }
}
#endif

// MARK: - Live transport without a seek window (iOS unified chrome)

#if !os(tvOS)
/// The rewind bar's control cluster when there is nothing to seek in:
/// Back and Forward render disabled, Pause/Play works, LIVE on the right.
/// Same glyphs, order, and sizes as RewindTransportBar_iOS.
struct LiveNoWindowTransport_iOS: View {
    let progress: PlayerProgressStore?
    @AppStorage(SkipIntervals.backKey) private var skipBackSeconds = SkipIntervals.defaultBack
    @AppStorage(SkipIntervals.forwardKey) private var skipForwardSeconds = SkipIntervals.defaultForward

    var body: some View {
        ZStack {
            HStack(spacing: 26) {
                circle(SkipIntervals.backSymbol(skipBackSeconds)) {}
                    .disabled(true)
                    .opacity(0.4)
                    .accessibilityLabel(SkipIntervals.backLabel(skipBackSeconds))
                if let progress {
                    ProgressStoreReader(progress: progress) { p in
                        circle(p.isPaused ? "play.fill" : "pause.fill") { p.userTogglePause() }
                            .accessibilityLabel(p.isPaused ? "Play" : "Pause")
                    }
                } else {
                    circle("pause.fill") {}.disabled(true).opacity(0.4)
                }
                circle(SkipIntervals.forwardSymbol(skipForwardSeconds)) {}
                    .disabled(true)
                    .opacity(0.4)
                    .accessibilityLabel(SkipIntervals.forwardLabel(skipForwardSeconds))
            }
            HStack {
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text("LIVE")
                        .scaledFont(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white)
                }
                .padding(.bottom, 56)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func circle(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))  // glyph in a fixed box: not text, stays fixed
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.black.opacity(0.55), in: Circle())
        }
    }
}
#endif

// MARK: - iPadOS overflow-menu adapter

#if !os(tvOS)
/// Thin wrapper that `@ObservedObject`s the audio tile's
/// `PlayerProgressStore` so SwiftUI re-renders the overflow menu
/// when audio/subtitle track lists, speed, sleep timer, or PiP
/// state change. Declared as a nested struct because `@ObservedObject`
/// has to live on a `View` and `PlaybackChromeOverlay` doesn't
/// directly hold the store (the store lookup is conditional on the
/// audio tile being registered, which happens asynchronously).
///
/// Wiring notes:
/// - Picture-in-Picture has no menu entry, PiP is swipe-home-only
///   (auto-PiP) and is gated by the Settings toggle. The
///   single-stream Coordinator builds the AVPictureInPictureController
///   eagerly in `makeUIViewController`; multiview currently does not
///   auto-PiP (known gap).
/// - `toggleStreamInfo` is a cosmetic state flip for now, the
///   stream-info overlay is a later Phase C.6 port.
/// - `toggleAudioOnly` mutates `progressStore.isAudioOnly` on the
///   audio tile's store. `PlaybackChromeOverlay` observes the same
///   store via `AudioOnlyForegroundOverlay` (below) and renders the
///   dark-wash + artwork foreground treatment when the flag is set.
///   Background-audio discipline (audio keeps playing with the app
///   closed when Audio-Only is on) is already honoured by
///   `Coordinator.didEnterBackground` via the same flag.
/// - `onMenuOpen`/`Close` pin `MultiviewChromeState` while the overflow
///   menu (and its nested sub-menus: Audio Track, Subtitles, Speed,
///   Aspect, Sleep Timer, Audio Only, AirPlay) is open, so the
///   auto-hiding chrome can't fade out from under the open menu after
///   the 5s timer. v1.7.x: this was previously a no-op on the
///   assumption that menu interaction already drove the chrome timer,
///   but opening the SwiftUI `Menu` does not call `reportInteraction()`,
///   so a stale fade could fire mid-menu. Now matches the tvOS pin on
///   `showTVOptions`.
private struct iPadOverflowAdapter: View {
    @ObservedObject var progressStore: PlayerProgressStore
    @Binding var sleepTimerEnd: Date?
    @Binding var showStreamInfo: Bool
    /// Gates the "Record Current Program" menu item. Passed down from
    /// `PlaybackChromeOverlay` which computes it from the audio tile's
    /// live EPG state (`canRecordCurrentProgram_iOS`).
    let canRecord: Bool
    /// Fired from the menu. The overlay flips `showRecordSheet` so the
    /// container presents `RecordProgramSheet`.
    let onRecord: () -> Void
    /// Switch Stream (Dispatcharr Direct Connect, admin only). Non-nil
    /// only when the audio tile's channel is eligible; flips
    /// `showSwitchStream` so the container presents `SwitchStreamView`.
    var onSwitchStream: (() -> Void)? = nil
    /// Switch Version for a solo VOD tile (container parity with the
    /// legacy cover; same store-driven context the tvOS panel reads).
    var versionOptions: [VODVersionOption] = []
    var currentVersionOptionID: Int? = nil
    var onSelectVersion: ((VODVersionOption) -> Void)? = nil
    /// True while the session is a solo VOD play; drives the menu's
    /// live-only gating truthfully.
    var isVODSession: Bool = false
    /// Pin / unpin the auto-hiding chrome while the menu popover is open
    /// (fired from `PlayerOverflowMenu`'s `.onAppear`/`.onDisappear`
    /// under `#if os(iOS)`). See the type doc comment.
    var onMenuOpen: (() -> Void)? = nil
    var onMenuClose: (() -> Void)? = nil
    /// Radio Mode (live single channel, local playback only); nil hides it.
    var onRadioMode: (() -> Void)? = nil

    var body: some View {
        PlayerOverflowMenu(
            versionOptions: versionOptions,
            currentVersionOptionID: currentVersionOptionID,
            switchVersionAction: onSelectVersion,
            audioTracks: progressStore.audioTracks,
            currentAudioTrackID: progressStore.currentAudioTrackID,
            subtitleTracks: progressStore.subtitleTracks,
            currentSubtitleTrackID: progressStore.currentSubtitleTrackID,
            speed: progressStore.speed,
            isLive: !isVODSession,
            sleepTimerEnd: sleepTimerEnd,
            showStreamInfo: showStreamInfo,
            isAudioOnly: progressStore.isAudioOnly,
            aspectMode: progressStore.aspectMode,
            canRecord: canRecord,
            audioSyncMs: progressStore.audioSyncMs,
            setAudioTrack: { [weak progressStore] in progressStore?.setAudioTrackAction?($0) },
            setAudioSync: progressStore.setAudioSyncAction == nil
                ? nil
                : { [weak progressStore] in progressStore?.setAudioSyncAction?($0) },
            setSubtitleTrack: { [weak progressStore] in progressStore?.setSubtitleTrackAction?($0) },
            setSpeed: { [weak progressStore] in progressStore?.setSpeedAction?($0) },
            setVideoScale: { [weak progressStore] in progressStore?.setVideoScale($0) },
            setSleepTimer: { newEnd in sleepTimerEnd = newEnd },
            toggleStreamInfo: { showStreamInfo.toggle() },
            recordAction: onRecord,
            switchStreamAction: onSwitchStream,
            radioModeAction: onRadioMode,
            onMenuOpen: onMenuOpen,
            onMenuClose: onMenuClose
        )
    }
}

// MARK: - Audio-Only foreground overlay

/// Dark-wash cover drawn over the sole video tile when the user has
/// flipped Audio Only in the overflow menu. Mirrors the legacy
/// `PlayerView.audioOnlyBackground` visual treatment (gradient +
/// music-note circle + channel name + "Audio Only" caption) so the
/// unified-player path looks the same to the user.
///
/// We deliberately do NOT touch mpv's `vid` property from the
/// foreground, parity with legacy behaviour. The video tile keeps
/// decoding underneath us; this overlay simply hides it. The GPU
/// cost is acceptable for the foreground case; the real power saving
/// kicks in on swipe-home, where `Coordinator.didEnterBackground`
/// sets `vid=no` for audio-only mode.
///
/// Separated from `iPadOverflowAdapter` so it can mount at the
/// chrome-overlay level (behind the top bar) rather than inside the
/// HStack of menu buttons.
private struct AudioOnlyForegroundOverlay: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject var progressStore: PlayerProgressStore
    let title: String

    var body: some View {
        ZStack {
            if progressStore.isAudioOnly {
                ZStack {
                    LinearGradient(
                        colors: [Color(hex: "0A0F0D"), Color(hex: "111916")],
                        startPoint: .top, endPoint: .bottom
                    )
                    .ignoresSafeArea()

                    VStack(spacing: 24) {
                        ZStack {
                            Circle()
                                .fill(Color.accentPrimary.opacity(0.15))
                                .frame(width: 140, height: 140)
                            Image(systemName: "music.note")
                                .scaledFont(.system(size: 56, weight: .light))
                                .foregroundStyle(LinearGradient.accentGradient)
                        }
                        .shadow(color: Color.accentPrimary.opacity(0.3), radius: 30)

                        Text(title)
                            .scaledFont(.title2.bold())
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)

                        Text("Audio Only")
                            .scaledFont(.subheadline)
                            .foregroundColor(.gray)
                    }
                }
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Audio only: \(title)")
                .accessibilityHint("Video is hidden. Audio continues playing. Tap the options button to show video.")
            }
        }
        // Animate flag transitions even when the parent doesn't wrap
        // the toggle in withAnimation. Keeps the fade consistent across
        // entry points (menu tap here, mirroring from elsewhere later).
        .animation(.easeInOut(duration: 0.25), value: progressStore.isAudioOnly)
    }
}
#endif

// MARK: - tvOS bottom chrome (inline below the tile)

#if os(tvOS)
/// Dedicated tvOS N=1 chrome that mounts INLINE inside
/// `MultiviewContainerView`'s root VStack, right below the grid
/// area. Contains the live program progress band and the twin
/// Options / Add Stream pills.
///
/// Why not a ZStack overlay like iOS? On tvOS an overlay that
/// fills the container puts the pills in the same "focus region"
/// as the sole tile above them, the focus engine can't route
/// D-pad-down from the tile to the pills because spatially they
/// occupy the same area. Worse, when the tile is made
/// non-focusable to let pills take focus, the whole screen loses
/// remote-input routing (the user reported: "D-pad, Select, and
/// Menu buttons do nothing"). An inline VStack sibling gives the
/// focus engine a clean spatial below-relationship, the tile
/// stays focusable, pills live below it, D-pad-down Just Works.
///
/// The container controls visibility: this view renders its
/// content unconditionally; the container wraps it in opacity +
/// animation based on `MultiviewChromeState.isVisible`. Focus
/// behaviour stays stable because the pills are always focusable
/// (the `allowsHitTesting` flip would break focus routing when
/// faded).
struct PlaybackBottomChrome_tvOS: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject var store: MultiviewStore

    /// The container's shared D-pad scrub controller. The timeline
    /// band is a focus target (D-pad UP from the transport cells);
    /// left/right while it's focused step this controller so the
    /// user watches the preview move on the band itself.
    @ObservedObject var dpadScrub: DpadScrubController

    /// Flag-gated by the container. Tapping Add Stream sets this
    /// true; container presents the channel-picker fullScreenCover.
    @Binding var showAddSheet: Bool

    /// Container toggles this to present `TVPlayerOptionsPanel` as
    /// an overlay above the grid.
    @Binding var showTVOptions: Bool

    /// Container presents `RecordProgramSheet` via fullScreenCover
    /// when this flips true. Tapped from the Record pill, gives
    /// users a way to record the currently-playing program without
    /// having to go back to the guide and long-press.
    @Binding var showRecordSheet: Bool

    /// Focus target binding from the container. Each pill attaches
    /// via `.focused(_:equals:)` so the container's D-pad-down
    /// handler can programmatically redirect focus to the first
    /// pill (Options) when the chrome appears from its
    /// collapsed-height state. Without this binding, tapping
    /// D-pad-down while chrome is faded would require the user to
    /// press again (first press = "reveal chrome", second press =
    /// "move focus to pill"); the binding folds both into one
    /// interaction.
    @FocusState.Binding var focusedChrome: MultiviewContainerView.ChromeFocusTarget?

    @EnvironmentObject private var chromeState: MultiviewChromeState

    /// Live Rewind: engine state drives the timeline band swap and the
    /// transport cells. Its 0.5s window publisher also provides the
    /// re-render cadence for the position readouts below.
    @ObservedObject private var liveRewind = LiveRewindEngine.shared

    /// Remote hint strip (Logan 2026-09-11). Synced preference, default ON.
    @AppStorage(showRemoteHintsKey) private var showRemoteHints = true
    /// Observed so a remap in Settings re-derives the strip live.
    @ObservedObject private var remoteStore = RemoteControlStore.shared
    /// The pre-map App Behaviors channel-flip toggle still suppresses a
    /// channelUp/channelDown mapping, so the strip drops that pair too.
    @AppStorage("appBehaviorsAppleTVChannelFlip") private var appleTVChannelFlip = true
    // Skip Intervals setting for the Rewind / Forward cells.
    @AppStorage(SkipIntervals.backKey) private var skipBackSeconds = SkipIntervals.defaultBack
    @AppStorage(SkipIntervals.forwardKey) private var skipForwardSeconds = SkipIntervals.defaultForward

    /// Pairs for this chrome, resolved from the current map and mode.
    /// Catch-up, VOD solo and a rolling Live Rewind all put short
    /// Left/Right on the timeline instead of their mapped actions.
    private var hintPairs: [RemoteHintPair] {
        let scrubbable = store.catchupTile != nil
            || store.vodSoloTile != nil
            || liveRewind.buffering
        return RemoteControlHints.livePlayerPairs(
            map: remoteStore.map,
            scrubbable: scrubbable,
            isPaused: store.audioProgressStore?.isPaused ?? false,
            channelFlipEnabled: appleTVChannelFlip
        )
    }

    /// Record pill availability (tvOS). v1.6.8 (B1 Phase 1): no
    /// longer gates on EPG, see `canRecordCurrentProgram_iOS`
    /// for full rationale. We only need a stream URL.
    private var canRecordCurrentProgram: Bool {
        guard let audioID = store.audioTileID,
              let audio = store.tiles.first(where: { $0.id == audioID })
        else { return false }
        return audio.item.streamURL != nil
    }

    /// The timeline band as a FOCUS TARGET (user request 2026-07-10:
    /// "navigate up from the buttons to the timeline and watch the
    /// scrubbing"). Left/right while focused steps the container's
    /// shared scrub controller - the same one the chrome-hidden HUD
    /// path uses - so the preview moves on this band live and the
    /// seek still commits ONCE after the presses stop. DOWN returns
    /// to the Pause cell (`.onMoveCommand` consumes moves while a
    /// focusable view holds focus, so the hop is explicit); UP is
    /// swallowed so it can never fall out to the container's
    /// channel-flip handler.
    @ViewBuilder
    private var scrubbableTimelineBand: some View {
        let preview = dpadScrub.active ? dpadScrub.targetMs : nil
        Group {
            if let cu = store.catchupTile?.catchup,
               let ps = store.audioProgressStore {
                CatchupTimelineBand(progress: ps, playback: cu,
                                    previewMs: preview,
                                    focused: focusedChrome == .timeline)
            } else if let vod = store.vodSoloTile,
                      let ps = store.audioProgressStore {
                VODTimelineBand(progress: ps, title: vod.item.name,
                                previewMs: preview,
                                focused: focusedChrome == .timeline)
            } else {
                LiveRewindTimelineBand(store: store,
                                       previewMs: preview,
                                       focused: focusedChrome == .timeline)
            }
        }
        .focusable(true)
        .focused($focusedChrome, equals: .timeline)
        .onMoveCommand { direction in
            switch direction {
            case .left:
                chromeState.reportInteraction()
                if !dpadScrub.holdActive { dpadScrub.step(-1, store: store) }
            case .right:
                chromeState.reportInteraction()
                if !dpadScrub.holdActive { dpadScrub.step(+1, store: store) }
            case .down:
                focusedChrome = .playPause
            case .up:
                break
            @unknown default:
                break
            }
        }
        .accessibilityLabel("Timeline")
        .accessibilityHint("Move left or right to scrub, then wait to jump there")
    }

    /// Spacing between control pills.
    private static let toolCellSpacing: CGFloat = 18

    /// Focused caption on the greyed transport cells.
    private static let noRewindCaption = "Enable Live Rewind in Settings"

    /// The center slot is the Pause CELL's natural width, i.e. the 68pt
    /// circle (the caption is an overlay and adds none), so the row reads
    /// compact and the center never moves.
    private static let centerCellWidth: CGFloat = 68

    /// True while a scrubbable window exists: catch-up replay, VOD solo,
    /// or a rolling Live Rewind buffer. The transport pills still RENDER
    /// without one (Android parity, Logan 2026-09-11), just dimmed - a
    /// press then falls through to the progress store, which is a no-op
    /// when there is no seekable window.
    private var hasTransportCells: Bool {
        store.catchupTile != nil || store.vodSoloTile != nil || liveRewind.buffering
    }

    private var isPausedNow: Bool { store.audioProgressStore?.isPaused ?? false }

    /// The center anchor: Pause, or Play while paused. Reads isPaused
    /// through ProgressStoreReader so the glyph follows the player.
    @ViewBuilder
    private var transportCenterCell: some View {
        if let ps = store.audioProgressStore {
            ProgressStoreReader(progress: ps) { p in centerCell(paused: p.isPaused) }
        } else {
            centerCell(paused: isPausedNow)
        }
    }

    private func centerCell(paused: Bool) -> some View {
        nativeToolButton(
            .playPause,
            icon: paused ? "play.fill" : "pause.fill",
            title: paused ? "Play" : "Pause",
            a11yLabel: paused ? "Play" : "Pause",
            a11yHint: "Pause playback"
        ) {
            chromeState.reportInteraction()
            store.audioProgressStore?.userTogglePause()
        }
    }

    /// Everything LEFT of the center pill, in focus order: the dev engine
    /// badge, connection-issue Retry, Record, Rewind.
    @ViewBuilder
    private var controlRowLeadingCells: some View {
        // Connection-issue Retry keeps its place before Record while the
        // live stream is unavailable, so the Siri remote has a reachable
        // re-tune (2026-07-12, Android parity).
        if store.audioProgressStore?.connectionIssueActive == true {
            nativeToolButton(
                .retry,
                icon: "arrow.clockwise",
                title: "Retry",
                a11yLabel: "Retry",
                a11yHint: "Reconnect the stream"
            ) {
                chromeState.reportInteraction()
                NotificationCenter.default.post(
                    name: .connectionIssueRetryRequested,
                    object: store.audioTileID
                )
            }
        }

        if canRecordCurrentProgram {
            nativeToolButton(
                .record,
                icon: "record.circle",
                title: "Record",
                iconColor: .red,
                a11yLabel: "Record current program",
                a11yHint: "Schedule a recording of what's currently airing on this channel"
            ) {
                chromeState.reportInteraction()
                showRecordSheet = true
            }
        }

        // Rewind and Forward ALWAYS render (Logan 2026-09-11). Without a
        // Live Rewind buffer (or a replay window) they grey out and their
        // caption says why; the press does nothing.
        nativeToolButton(
            .rewind30,
            icon: SkipIntervals.backSymbol(skipBackSeconds),
            title: hasTransportCells ? "Rewind" : Self.noRewindCaption,
            dimmed: !hasTransportCells,
            a11yLabel: "Rewind \(skipBackSeconds) seconds",
            a11yHint: hasTransportCells
                ? "Jump back \(skipBackSeconds) seconds"
                : Self.noRewindCaption
        ) {
            guard hasTransportCells else { return }
            chromeState.reportInteraction()
            if let ps = store.audioProgressStore {
                ps.seekAction?(max(0, ps.currentMs - SkipIntervals.backMs))
            }
        }
    }

    /// Everything RIGHT of the center pill, in focus order: Forward, Go
    /// Live, Multiview, Options.
    @ViewBuilder
    private var controlRowTrailingCells: some View {
        nativeToolButton(
            .forward30,
            icon: SkipIntervals.forwardSymbol(skipForwardSeconds),
            title: hasTransportCells ? "Forward" : Self.noRewindCaption,
            dimmed: !hasTransportCells,
            a11yLabel: "Forward \(skipForwardSeconds) seconds",
            a11yHint: hasTransportCells
                ? "Jump forward \(skipForwardSeconds) seconds"
                : Self.noRewindCaption
        ) {
            guard hasTransportCells else { return }
            chromeState.reportInteraction()
            if let ps = store.audioProgressStore {
                ps.seekAction?(ps.currentMs + SkipIntervals.forwardMs)
            }
        }

        if liveRewind.timeshifting {
            nativeToolButton(
                .goLive,
                icon: "forward.end.fill",
                title: "Go Live",
                a11yLabel: "Go live",
                a11yHint: "Return to the live broadcast"
            ) {
                chromeState.reportInteraction()
                let window = Int32(clamping: max(Int64(1), liveRewind.headWallMs - liveRewind.tailWallMs))
                store.audioProgressStore?.seekAction?(window)
            }
        }

        // Catch-up is a single archived replay; multiview alongside it
        // isn't supported, so hide the Multiview pill.
        if store.catchupTile == nil {
            nativeToolButton(
                .addStream,
                icon: "square.grid.2x2",
                title: "Multiview",
                a11yLabel: "Add a multiview tile",
                a11yHint: "Pick another channel to watch alongside this one"
            ) {
                chromeState.reportInteraction()
                showAddSheet = true
            }
        }

        nativeToolButton(
            .options,
            icon: "slider.horizontal.3",
            title: "Options",
            a11yLabel: "Options",
            a11yHint: "Change audio track, subtitles, sleep timer, or stream info"
        ) {
            chromeState.reportInteraction()
            debugLog("[MV-Cmd] Options pill pressed \u{2192} showTVOptions=true | audioTileID=\(store.audioTileID ?? "nil") tiles=\(store.tiles.count) audioStore=\(store.audioProgressStore == nil ? "nil" : "ok")")
            showTVOptions = true
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            // Live program progress band, program name + progress
            // bar + time remaining. Non-focusable; informational.
            // With a Live Rewind session rolling, the band becomes the
            // rewind timeline over [buffer tail .. live edge] instead.
            if store.catchupTile != nil || store.vodSoloTile != nil || liveRewind.buffering {
                // Scrubbable timeline (catch-up over the pinned
                // programme duration / live rewind over the buffer
                // window). A focus target: D-pad UP from the cells
                // lands here, left/right steps the shared scrub with
                // the preview moving on the band, DOWN returns to the
                // Pause cell. The catch-up band observes the progress
                // store directly - no rewind engine ticks to drive
                // re-renders in that mode.
                scrubbableTimelineBand
                    .padding(.horizontal, 80)
            } else {
                PlaybackLiveProgressBand(store: store)
                    .padding(.horizontal, 80)
            }

            // Modern player chrome (DEFAULT): the controls mirror the native
            // AVPlayerViewController transport (frosted circular tool cells,
            // bottom-RIGHT, label under the focused cell) for BOTH engines, so
            // the custom chrome and the system player read as ONE design (user
            // direction: no differing control styles between screens). Gated on
            // `useModernPlayerChrome` (default on, decoupled from the AVPlayer
            // engine) so it can be reverted to the legacy labeled pill row (the
            // `else` branch) via UserDefaults without a code change.
            if PlaybackFeatureFlags.useModernPlayerChrome {
            // Control row (Logan 2026-09-11): ALWAYS the six cells -
            // Record, Rewind, Pause (Play when paused), Forward,
            // Multiview, Options - in the modern style (frosted circle,
            // caption only under the focused cell), with the Pause cell
            // anchored on the SCREEN center. A ZStack, not one HStack, so
            // a side cell appearing (Record only when the program is
            // recordable, Retry only on a connection issue, Go Live only
            // while timeshifting) can never shift the center. The center
            // slot is the cell's natural 68pt circle, and captions are
            // overlays that add no width, so the row stays compact at
            // 18pt spacing. Focus order stays left to right because the
            // focus engine reads geometry, not declaration order.
            // Two equal flexible halves around a fixed center slot: the
            // leading group hugs the RIGHT edge of the left half and the
            // trailing group the LEFT edge of the right half, so the six
            // cells sit together at 18pt gaps with Pause on the screen
            // center. (A ZStack with full-width frames aligned .trailing
            // and .leading pushed the groups to the screen EDGES: the
            // spread Logan saw twice, 2026-09-11.)
            HStack(alignment: .center, spacing: Self.toolCellSpacing) {
                HStack(alignment: .center, spacing: Self.toolCellSpacing) {
                    controlRowLeadingCells
                }
                .frame(maxWidth: .infinity, alignment: .trailing)

                transportCenterCell
                    .frame(width: Self.centerCellWidth)

                HStack(alignment: .center, spacing: Self.toolCellSpacing) {
                    controlRowTrailingCells
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
            // Engine badge (dev aid, only while an AVPlayer toggle is on):
            // parked at the left edge of the band, where it used to live,
            // so it never joins the control row (Logan 2026-09-11).
            .overlay(alignment: .leading) {
                if (PlaybackFeatureFlags.avPlayerForHLS || PlaybackFeatureFlags.avPlayerRemuxTS),
                   let audioID = store.audioTileID,
                   let engine = store.tileEngines[audioID] {
                    Text(engine)
                        .scaledFont(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .focusable(false)
                        .padding(.leading, 80)
                }
            }
            // Resolution + frame rate readout, mirroring the engine badge
            // at the other edge (Logan 2026-09-11). Not a dev aid: it is
            // shown whenever the stream's format is known.
            .overlay(alignment: .trailing) {
                if let audioStore = store.audioProgressStore {
                    TVVideoFormatBadge(progress: audioStore)
                        .padding(.trailing, 80)
                }
            }
            } else {
                HStack(spacing: 20) {
                    // Render Options first (leftmost) so D-pad-right
                    // from it lands on `+`. User mental model:
                    // "[adjust this stream] | [record it] | [add another stream]".
                    optionsButton
                    if canRecordCurrentProgram {
                        recordButton
                    }
                    addButton
                }
            }

            // Remote hint strip (Logan 2026-09-11): the LAST row of the
            // bottom control block, under the timeline / transport rows,
            // centered on screen. It is extra height, so no existing
            // control moves; it lives inside the chrome so it appears and
            // fades with it, and it is neither focusable nor hit-testable.
            // Pairs come from the CURRENT remote map (this chrome is the
            // one that actually runs the mapped executor).
            if showRemoteHints {
                RemoteHintStrip(pairs: hintPairs)
                    .padding(.horizontal, 80)
                    .padding(.top, -2)
            }
        }
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        // A focus move between cells is a user action: it must re-arm the
        // 3 s fade like a press does. Nothing reported it before, so the
        // chrome timed out mid-navigation once the fade dropped from 5 s
        // to 3 s (Logan 2026-09-11).
        .onChange(of: focusedChrome) { _, new in
            // Only a move ONTO a cell counts. When the fade hides the
            // chrome, focus leaves it (new == nil) and reporting that
            // re-showed the chrome forever (Logan 2026-09-11).
            if new != nil { chromeState.reportInteraction() }
        }
        // One continuous band behind the WHOLE bottom block - timeline,
        // labels, control cells and the hint strip (Logan 2026-09-11).
        // Replaces the old two-stop gradient scrim so there is a single
        // background, not two: full screen width, black at 55%, flush
        // with the bottom edge, starting 24pt above the topmost element
        // (this block's own top inset). Contents stay inside it, and it
        // fades with the chrome because it is part of it.
        .background(
            Color.black.opacity(playerChromeBandOpacity)
                .ignoresSafeArea(edges: [.horizontal, .bottom])
        )
        // `.focusSection()` on the pill row's parent registers
        // this view as its own focus anchor so the engine routes
        // D-pad-down from the tile above cleanly into here.
        .focusSection()
        // Apple TV 2026-10-13: chrome opened by Select left focus on the
        // video, so the second Select only re-armed the hide timer and
        // never paused. Opened by Select, the chrome lands on Pause.
        .onAppear {
            guard chromeState.lastReason == "tap" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if focusedChrome == nil {
                    focusedChrome = .playPause
                    debugLog("[CHROME] focus -> Pause (chrome opened by Select)")
                }
            }
        }
    }

    /// One native-style tool cell: frosted circle, icon-only at rest;
    /// the focused cell turns white with a dark icon and shows its
    /// title underneath, exactly the AVPlayerViewController transport
    /// behavior. The fixed-height label slot keeps the circles from
    /// jumping when focus moves.
    private var addButton: some View {
        // Own the focus ring so it follows the pill's Capsule shape. The
        // shared TVNoHighlightButtonStyle draws a RoundedRectangle(14) ring
        // that reads boxy on a capsule, so suppress it (drawsFocusRing:
        // false) and draw a Capsule accent ring here instead.
        let isFocused = focusedChrome == .addStream
        return Button {
            chromeState.reportInteraction()
            showAddSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2")
                    .scaledFont(.system(size: 26, weight: .semibold))
                Text("Multiview")
                    .scaledFont(.system(size: 24, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    isFocused ? Color.accentPrimary : Color.white.opacity(0.22),
                    lineWidth: isFocused ? 4 : 1
                )
            )
        }
        .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
        .focused($focusedChrome, equals: .addStream)
        .accessibilityLabel("Add a multiview tile")
        .accessibilityHint("Pick another channel to watch alongside this one")
    }

    private var optionsButton: some View {
        let isFocused = focusedChrome == .options
        return Button {
            chromeState.reportInteraction()
            debugLog("[MV-Cmd] Options pill pressed → showTVOptions=true | audioTileID=\(store.audioTileID ?? "nil") tiles=\(store.tiles.count) audioStore=\(store.audioProgressStore == nil ? "nil" : "ok")")
            showTVOptions = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .scaledFont(.system(size: 24, weight: .semibold))
                Text("Options")
                    .scaledFont(.system(size: 24, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    isFocused ? Color.accentPrimary : Color.white.opacity(0.22),
                    lineWidth: isFocused ? 4 : 1
                )
            )
        }
        .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
        .focused($focusedChrome, equals: .options)
        .accessibilityLabel("Options")
        .accessibilityHint("Change audio track, subtitles, sleep timer, or stream info")
    }

    /// Record pill, presents `RecordProgramSheet` for the audio
    /// tile's currently-playing program. Saves the user a trip
    /// back to the guide + long-press when they're already watching
    /// something they want to record. Shown only when the audio
    /// tile has EPG data (`canRecordCurrentProgram`). Red record
    /// dot icon reads as the universal recording vocabulary; pill
    /// style matches Options / Add Stream.
    private var recordButton: some View {
        let isFocused = focusedChrome == .record
        return Button {
            chromeState.reportInteraction()
            showRecordSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "record.circle")
                    .scaledFont(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.red)
                Text("Record")
                    .scaledFont(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    isFocused ? Color.accentPrimary : Color.white.opacity(0.22),
                    lineWidth: isFocused ? 4 : 1
                )
            )
        }
        .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
        .focused($focusedChrome, equals: .record)
        .accessibilityLabel("Record current program")
        .accessibilityHint("Schedule a recording of what's currently airing on this channel")
    }

    private func nativeToolButton(
        _ target: MultiviewContainerView.ChromeFocusTarget,
        icon: String,
        title: String,
        iconColor: Color = .white,
        dimmed: Bool = false,
        a11yLabel: String,
        a11yHint: String,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedChrome == target
        return Button(action: action) {
            TVPlayerToolCellVisual(icon: icon, title: title,
                                   iconColor: iconColor, dimmed: dimmed,
                                   focused: isFocused)
        }
        .buttonStyle(TVNoHighlightButtonStyle(drawsFocusRing: false))
        .focused($focusedChrome, equals: target)
        .accessibilityLabel(a11yLabel)
        .accessibilityHint(a11yHint)
    }
}

#endif

/// Resolution + frame rate readout for the tvOS player band, e.g.
/// "1080p \u{00B7} 59.94 fps" (Logan 2026-09-11). Mirrors the engine
/// badge's capsule at the other edge, but it is NOT a dev aid: it shows
/// whenever the format is known. The frame rate is omitted while
/// unknown, and the whole badge stays away until something is known.
///
/// Source is `StreamInfo`, which both engines already fill: the AVPlayer
/// driver from the item's `presentationSize` KVO plus the video track's
/// `nominalFrameRate` / `currentVideoFrameRate`, and mpv from
/// `video-params/w`,`/h` with `estimated-vf-fps` falling back to
/// `container-fps`. Both repopulate on every item / track change, so the
/// badge follows a channel flip or a version switch on its own.
struct TVVideoFormatBadge: View {
    /// OBSERVED, not read once: `streamInfo` is published and lands late
    /// (resolution on the presentationSize callback, frame rate once
    /// frames render), so the badge has to re-render with it.
    @ObservedObject var progress: PlayerProgressStore
    /// Text size. tvOS keeps 18; the iOS chrome passes a device-scaled
    /// size (iPad near the TV size, iPhone landscape smaller).
    var fontSize: CGFloat = 18
    /// Text alpha on the grey capsule. The single player keeps 0.55;
    /// Multiview tiles pass 0.85 so the pill reads over moving video
    /// (Android parity).
    var textOpacity: Double = 0.55

    private var info: StreamInfo? { progress.streamInfo }

    /// Audio-only program (GH #90): "AAC 48 kHz · 128 kbps", the bitrate
    /// part omitted when unknown. Android parity wording.
    static func audioText(for info: StreamInfo?) -> String? {
        guard let info else { return nil }
        let raw = info.audioCodec.trimmingCharacters(in: .whitespaces).lowercased()
        let codec: String
        switch raw {
        case "": return nil
        case "aac", "mp4a", "aach", "aacl": codec = "AAC"
        case "ac-3", "ac3": codec = "AC-3"
        case "ec-3", "eac3", "e-ac-3": codec = "E-AC-3"
        case ".mp3", "mp3": codec = "MP3"
        case ".mp2", "mp2", ".mp1", "mp1": codec = "MP2"
        default: codec = raw.uppercased()
        }
        var out = codec
        if info.sampleRate > 0 {
            let khz = Double(info.sampleRate) / 1000
            let isWhole = abs(khz - khz.rounded()) < 0.05
            out += " " + (isWhole ? String(Int(khz.rounded())) : String(format: "%.1f", khz)) + " kHz"
        }
        if info.bitrate > 0 {
            out += " \u{00B7} \(Int((info.bitrate * 8 / 1000).rounded())) kbps"
        }
        return out
    }

    static func text(for info: StreamInfo?) -> String? {
        guard let info, info.height > 0 else { return nil }
        // "i" for an interlaced source (broadcast 1080i), "p" otherwise.
        var out = "\(info.height)\(info.isInterlaced ? "i" : "p")"
        if info.fps > 0 {
            let rounded = (info.fps * 100).rounded() / 100
            let isWhole = abs(rounded - rounded.rounded()) < 0.005
            let rate = isWhole
                ? String(Int(rounded.rounded()))
                : String(format: "%.2f", rounded)
            out += " \u{00B7} \(rate) fps"
        }
        return out
    }

    var body: some View {
        if let text = progress.isAudioOnlyProgram ? Self.audioText(for: info) : Self.text(for: info) {
            Text(text)
                .scaledFont(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white.opacity(textOpacity))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, fontSize * 16 / 18)
                .padding(.vertical, fontSize * 10 / 18)
                .background(.ultraThinMaterial, in: Capsule())
                #if os(tvOS)
                .focusable(false)
                #endif
                .accessibilityLabel(progress.isAudioOnlyProgram ? "Audio format \(text)" : "Video format \(text)")
        }
    }
}

#if os(tvOS)

#if os(tvOS)
/// The circular tool cell's VISUAL, shared by the unified live chrome
/// and the legacy player transport (catch-up/VOD/recordings): frosted
/// circle that inverts to solid white with a black icon when focused,
/// title fading in beneath. ONE implementation so the two players can
/// never drift apart again (user directive 2026-07-10 after three
/// rounds of lookalike coloring mismatches). Visual only - each host
/// wires its own focus system and passes `focused`.
struct TVPlayerToolCellVisual: View {
    let icon: String
    let title: String
    var iconColor: Color = .white
    /// Unavailable in the current state (Logan 2026-09-11): the icon
    /// greys to 40% and the cell stays focusable so the caption can say
    /// WHY, but its press does nothing.
    var dimmed: Bool = false
    let focused: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .opacity(focused ? 0 : 1)
                Circle()
                    .fill(Color.white)
                    .opacity(focused ? 1 : 0)
                Image(systemName: icon)
                    .scaledFont(.system(size: 26, weight: .semibold))
                    .foregroundStyle(
                        iconColor == .red ? Color.red.opacity(dimmed ? 0.4 : 1)
                            : (focused ? Color.black : Color.white).opacity(dimmed ? 0.4 : 1)
                    )
            }
            .frame(width: 68, height: 68)
            .scaleEffect(focused ? 1.12 : 1.0)
            .animation(.easeOut(duration: 0.15), value: focused)

            // Height reserved in the layout, but the caption itself is an
            // OVERLAY: a long caption ("Enable Live Rewind in Settings")
            // must not widen the cell, which is what spread the row out
            // (Logan 2026-09-11). An unconstrained Color.clear is
            // INFINITELY flexible and did the spreading all by itself, so
            // it carries the circle's exact width.
            Color.clear
                .frame(width: 68, height: 24)
        }
        // Hug: every cell is exactly the circle's width, so the side
        // groups sit flush against the center slot at 18pt spacing.
        .frame(width: 68)
        .fixedSize(horizontal: true, vertical: false)
        .overlay(alignment: .bottom) {
            Text(title)
                .scaledFont(.system(size: 20, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .opacity(focused ? 1 : 0)
                .frame(minHeight: 24)
        }
    }
}
#endif

/// Extracted standalone live-progress band view so
/// `PlaybackBottomChrome_tvOS` can reuse the same layout as
/// `PlaybackChromeOverlay.liveProgressBand`. Both read program
/// metadata off the sole tile's `ChannelDisplayItem`; renders
/// nothing when EPG data is missing.
struct PlaybackLiveProgressBand: View {
    @ObservedObject var store: MultiviewStore

    var body: some View {
        if let tile = store.tiles.first,
           let start = tile.item.currentProgramStart,
           let end = tile.item.currentProgramEnd {
            let now = Date()
            let total = end.timeIntervalSince(start)
            let elapsed = now.timeIntervalSince(start)
            let fraction = total > 0 ? min(1, max(0, elapsed / total)) : 0
            let remaining = max(0, end.timeIntervalSince(now))
            let mins = Int(remaining / 60)
            let remainingText = mins > 0 ? "\(mins) min remaining" : "Ending soon"
            let programName = tile.item.currentProgram ?? ""

            VStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white.opacity(0.2))
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * fraction)
                    }
                }
                .frame(height: 6)

                HStack {
                    if !programName.isEmpty {
                        Text(programName)
                            .scaledFont(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(remainingText)
                        .scaledFont(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                programName.isEmpty
                    ? "\(remainingText)"
                    : "\(programName), \(remainingText)"
            )
        }
    }
}

/// Live Rewind timeline band (tvOS native chrome): track spanning the
/// rewind window, programme name + remaining on the LEFT, LIVE or the
/// behind-live counter on the RIGHT (the locked transport layout).
/// Position values are truthful to the shifted playback point; the
/// engine's 0.5s window publisher drives re-render.
struct LiveRewindTimelineBand: View {
    @ObservedObject var store: MultiviewStore
    @ObservedObject private var liveRewind = LiveRewindEngine.shared
    /// Non-nil while a D-pad scrub is in flight: the band shows the
    /// scrub PREVIEW position instead of the playhead (no seek happens
    /// until the scrub commits - a seek is a whole re-tune here).
    var previewMs: Int32? = nil
    /// True while the band itself holds chrome focus (the `.timeline`
    /// target): brightens the track and shows a playhead thumb.
    var focused: Bool = false

    var body: some View {
        let window = max(Int64(1), liveRewind.headWallMs - liveRewind.tailWallMs)
        let posMs = Int64(previewMs ?? store.audioProgressStore?.currentMs ?? 0)
        let current = (previewMs != nil || liveRewind.timeshifting) ? min(posMs, window) : window
        let fraction = Double(current) / Double(window)
        let behindMs = window - current
        let showBehind = (previewMs != nil || liveRewind.timeshifting) && behindMs > 5_000
        let programme = store.tiles.first?.item.currentProgram ?? ""
        let remainingText: String? = {
            guard let end = store.tiles.first?.item.currentProgramEnd else { return nil }
            let wall = liveRewind.tailWallMs + current
            let rem = max(0, Int64(end.timeIntervalSince1970 * 1000) - wall)
            let mins = Int(rem / 60_000)
            if mins >= 60 { return "\(mins / 60) h \(mins % 60) min remaining" }
            return mins > 0 ? "\(mins) min remaining" : "Ending soon"
        }()

        VStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(focused ? 0.35 : 0.2))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * CGFloat(max(0, min(1, fraction))))
                    if focused {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 16, height: 16)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .offset(x: geo.size.width * CGFloat(max(0, min(1, fraction))) - 8)
                    }
                }
            }
            .frame(height: 6)

            HStack(spacing: 14) {
                if !programme.isEmpty {
                    Text(programme)
                        .scaledFont(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                if let remainingText {
                    Text(remainingText)
                        .scaledFont(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                Text(showBehind
                     ? String(format: "-%d:%02d", behindMs / 60_000, (behindMs / 1000) % 60)
                     : "LIVE")
                    .scaledFont(.system(size: 18, weight: .bold))
                    .foregroundStyle(showBehind
                                     ? Color.white.opacity(0.8)
                                     : Color.accentColor)
            }
        }
        // NO .focusable(false) here: the chrome wraps this band in a
        // .focusable(true) `.timeline` focus target, and an inner
        // focusable(false) silently wins over the outer wrapper (the
        // band could never take focus - user report 2026-07-10). The
        // HUD mount stays non-focusable via its own modifier.
    }
}

/// Catch-up variant of the timeline band: playback position over the
/// programme's pinned duration (the archive stream reports no duration
/// of its own; `programDurationMs` comes from the EPG entry). Unlike
/// LiveRewindTimelineBand there is no engine publishing window ticks,
/// so this observes the tile's progress store directly for re-renders.
struct CatchupTimelineBand: View {
    @ObservedObject var progress: PlayerProgressStore
    let playback: CatchupPlayback
    /// Non-nil while a D-pad scrub is in flight: show the scrub
    /// PREVIEW position instead of the playhead.
    var previewMs: Int32? = nil
    /// True while the band itself holds chrome focus (the `.timeline`
    /// target): brightens the track and shows a playhead thumb.
    var focused: Bool = false

    var body: some View {
        let duration = max(Int32(1), playback.programDurationMs)
        let current = min(max(0, previewMs ?? progress.currentMs), duration)
        let fraction = Double(current) / Double(duration)

        VStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(focused ? 0.35 : 0.2))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * CGFloat(max(0, min(1, fraction))))
                    if focused {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 16, height: 16)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .offset(x: geo.size.width * CGFloat(max(0, min(1, fraction))) - 8)
                    }
                }
            }
            .frame(height: 6)

            HStack(spacing: 14) {
                Text(playback.title)
                    .scaledFont(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer()
                Text("\(Self.clock(current)) / \(Self.clock(duration))")
                    .scaledFont(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .monospacedDigit()
            }
        }
        // NO .focusable(false) here - see LiveRewindTimelineBand.
    }

    private static func clock(_ ms: Int32) -> String {
        let total = Int(ms) / 1000
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Timeline band for a solo VOD tile: the catch-up band's shape with
/// the duration read from the progress store (the AVPlayer driver
/// publishes it at readyToPlay) instead of a pinned programme length.
struct VODTimelineBand: View {
    @ObservedObject var progress: PlayerProgressStore
    let title: String
    var previewMs: Int32? = nil
    var focused: Bool = false

    var body: some View {
        let duration = max(Int32(1), progress.durationMs)
        let current = min(max(0, previewMs ?? progress.currentMs), duration)
        let fraction = Double(current) / Double(duration)

        VStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(focused ? 0.35 : 0.2))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * CGFloat(max(0, min(1, fraction))))
                    if focused {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 16, height: 16)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .offset(x: geo.size.width * CGFloat(max(0, min(1, fraction))) - 8)
                    }
                }
            }
            .frame(height: 6)

            HStack(spacing: 14) {
                Text(title)
                    .scaledFont(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer()
                Text("\(Self.clock(current)) / \(Self.clock(duration))")
                    .scaledFont(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .monospacedDigit()
            }
        }
        // NO .focusable(false) here - see LiveRewindTimelineBand.
    }

    private static func clock(_ ms: Int32) -> String {
        let total = Int(ms) / 1000
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// ONE D-pad left/right scrub implementation for live rewind AND
/// catch-up (task #147 milestone 2). Presses with the chrome hidden
/// step a PREVIEW position - no seek per press, because a seek is a
/// whole re-tune (relay window re-open / archive URL rebuild) in both
/// modes. Holding a direction accelerates 1x..12x (10s base step, the
/// legacy VOD scrub feel), and the seek commits ONCE through the
/// progress store's per-mode `seekAction` 650ms after the presses
/// stop. `active` drives the scrub HUD (timeline band only) in
/// MultiviewContainerView.
@MainActor
final class DpadScrubController: ObservableObject {
    /// HUD visibility: turns on at the first step, lingers ~1.5s past
    /// the commit so the user sees where playback landed.
    @Published var active = false
    /// Preview position within the mode's timeline (buffer window for
    /// live rewind, programme duration for catch-up).
    @Published var targetMs: Int32 = 0

    /// True while a UIKit hold-repeat loop (ScrubHoldDetector) is
    /// driving steps. Discrete `.onMoveCommand` step call sites check
    /// this so a press that both starts a hold AND delivers move
    /// events can't double-step.
    var holdActive = false

    private var accelCount = 0
    private var lastDirection = 0
    private var scrubbing = false
    private var commitTask: Task<Void, Never>? = nil
    private var hideTask: Task<Void, Never>? = nil
    /// Last committed seek target, kept until the playhead actually
    /// arrives near it. A VOD seek through the MKV remuxer reopens the
    /// source stream, and for several seconds the player still reports
    /// the OLD position -- so a scrub sequence started in that window
    /// used to re-seed from the stale playhead and its commit silently
    /// cancelled the seek the user just made (tester 2026-08-31:
    /// "keeps going back to where it was previously playing").
    private var pendingCommitMs: Int32? = nil
    private var pendingCommitAt: Date? = nil

    /// Returns false when neither mode has a scrubbable timeline (live
    /// with rewind off) so the caller can let the press fall through.
    @discardableResult
    func step(_ dir: Int, store: MultiviewStore) -> Bool {
        let endMs: Int32
        let isVOD = store.vodSoloTile != nil
        let isCatchup = store.catchupTile != nil
        if let cu = store.catchupTile?.catchup {
            endMs = max(1, cu.programDurationMs)
        } else if isVOD {
            // VOD scrubs over the title's full duration; the driver
            // publishes it once the item is ready. 0 = not ready yet,
            // refuse the scrub rather than divide into a zero window.
            let d = store.audioProgressStore?.durationMs ?? 0
            guard d > 0 else { return false }
            endMs = d
        } else {
            let rewind = LiveRewindEngine.shared
            guard rewind.buffering else { return false }
            endMs = Int32(clamping: max(Int64(1), rewind.headWallMs - rewind.tailWallMs))
        }
        hideTask?.cancel()
        commitTask?.cancel()
        if !scrubbing {
            scrubbing = true
            accelCount = 0
            // Seed from the playhead. At the live edge (rewind mode,
            // not timeshifting) the playhead IS the window end.
            if isCatchup || isVOD || LiveRewindEngine.shared.timeshifting {
                let playheadMs = max(0, store.audioProgressStore?.currentMs ?? 0)
                // If the previous commit's seek is still in flight (the
                // playhead has not moved to within 3s of it and the
                // commit is recent), seed from the committed target so
                // consecutive scrubs chain instead of reverting.
                if let pending = pendingCommitMs,
                   let at = pendingCommitAt,
                   Date().timeIntervalSince(at) < 20,
                   abs(Int64(playheadMs) - Int64(pending)) > 3_000 {
                    targetMs = min(max(0, pending), endMs)
                } else {
                    pendingCommitMs = nil
                    pendingCommitAt = nil
                    targetMs = min(playheadMs, endMs)
                }
            } else {
                targetMs = endMs
            }
        }
        if dir == lastDirection { accelCount += 1 } else { accelCount = 0 }
        lastDirection = dir
        let mult = Int64(min(12, 1 + accelCount / 2))
        // A single press (including the discrete step a hold delivers
        // before it is recognized) moves by the Skip Intervals setting;
        // the hold loop keeps the accelerating 10 s x mult scrub.
        let stepMs = holdActive ? Int64(dir) * SkipIntervals.holdStepMs * mult : SkipIntervals.stepMs(dir)
        let stepped = Int64(targetMs) + stepMs
        targetMs = Int32(max(0, min(Int64(endMs), stepped)))
        active = true
        debugLog("[DPAD-SCRUB] step dir=\(dir) x\(mult) -> \(targetMs)/\(endMs)ms \(isCatchup ? "catchup" : (isVOD ? "vod" : "rewind"))")
        let seek = store.audioProgressStore?.seekAction
        commitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self else { return }
            self.scrubbing = false
            debugLog("[DPAD-SCRUB] commit \(self.targetMs)ms")
            self.pendingCommitMs = self.targetMs
            self.pendingCommitAt = Date()
            seek?(self.targetMs)
            self.hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                self?.active = false
            }
        }
        return true
    }

    /// Drop an in-flight scrub without committing (Menu pressed, chrome
    /// summoned, session exited). Playback stays where it was.
    func cancel() {
        commitTask?.cancel()
        hideTask?.cancel()
        scrubbing = false
        active = false
    }
}

/// Band-only overlay shown while a D-pad scrub is in flight with the
/// chrome hidden: the mode's timeline band in preview mode over the
/// same bottom scrim the full chrome uses. Never focusable.
struct DpadScrubHUD: View {
    @ObservedObject var store: MultiviewStore
    @ObservedObject var scrub: DpadScrubController

    var body: some View {
        Group {
            if let cu = store.catchupTile?.catchup,
               let ps = store.audioProgressStore {
                CatchupTimelineBand(progress: ps, playback: cu, previewMs: scrub.targetMs)
            } else if let vod = store.vodSoloTile,
                      let ps = store.audioProgressStore {
                VODTimelineBand(progress: ps, title: vod.item.name, previewMs: scrub.targetMs)
            } else {
                LiveRewindTimelineBand(store: store, previewMs: scrub.targetMs)
            }
        }
        .padding(.horizontal, 80)
        .padding(.top, 24)
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.45), .black.opacity(0.7)],
                startPoint: .top,
                endPoint: .bottom
            )
            .padding(.top, -30)
        )
        .allowsHitTesting(false)
        .focusable(false)
    }
}
#endif

#if !os(tvOS)
/// Where the player's top-row right-hand button group starts (global x), so
/// the channel info card (HomeView ChannelInfoBanner) stops short of it.
/// 0: not on screen.
@MainActor
final class PlayerTopRowLayout: ObservableObject {
    static let shared = PlayerTopRowLayout()
    @Published private(set) var trailingGroupMinX: CGFloat = 0

    func noteTrailingGroup(minX: CGFloat) {
        let v = minX.rounded()
        if v != trailingGroupMinX { trailingGroupMinX = v }
    }
}
#endif

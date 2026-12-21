import SwiftUI
import SwiftData
import os
#if os(iOS)
import UIKit
#endif
#if os(iOS)
import Network
#elseif os(tvOS)
// Network (NWPathMonitor) is available, used by `TVLANProbe` below to
// re-probe the home-server on network-change transitions.
import Network
#endif

// MARK: - Main Thread Hang Detector
/// Permanent main-thread hang detector (Logan 2026-09-12: "Apple TV lag is
/// still awful", 20-30 s for a click to register). It pings the main thread
/// from a background thread every 250 ms and writes every block longer than
/// `hangThreshold` to the DEBUG LOG (not `print`), so the next field log names
/// the stall without a profiler attached.
///
/// Why it was rewritten: the previous version was `#if DEBUG` only and used
/// `print`, so nothing about a hang ever reached `aerio_debug_logs.txt`. The
/// 2026-09-12 session (atvlogs/session7.txt) had to be read by INFERRING
/// stalls from the `[TAB] bodies/1s` flush drifting to 13-16 s apart
/// (14:20:58 -> 14:21:14 -> 14:21:31) because no hang line existed.
///
/// Attribution without symbolication: every expensive main-actor operation
/// wraps itself in `MainThreadWatchdog.trace("label") { ... }`, and a hang
/// line reports the breadcrumb that was open when the block started. A
/// post-unblock `Thread.callStackSymbols` snapshot is still logged for a long
/// freeze, which is cheap and occasionally names the frame directly.
final class MainThreadWatchdog: @unchecked Sendable {
    static let shared = MainThreadWatchdog()

    /// Anything above this is a visible stutter on tvOS (one dropped frame is
    /// 16 ms; 250 ms is a press that "did not register").
    private static let hangThreshold: TimeInterval = 0.25
    /// Above this the log also carries a stack snapshot taken once main frees up.
    private static let freezeThreshold: TimeInterval = 2.0

    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var openBreadcrumbs: [(label: String, at: CFAbsoluteTime)] = []
    private var started = false

    // MARK: Breadcrumbs

    /// Marks a main-actor operation so a hang can name it. Cheap: two locked
    /// array mutations per call, no allocation beyond the label.
    func begin(_ label: String) {
        lock.lock(); openBreadcrumbs.append((label, CFAbsoluteTimeGetCurrent())); lock.unlock()
    }

    func end(_ label: String) {
        lock.lock()
        if let idx = openBreadcrumbs.lastIndex(where: { $0.label == label }) {
            openBreadcrumbs.remove(at: idx)
        }
        lock.unlock()
    }

    /// Scoped form. Use around any whole-map publish, SwiftData save, or other
    /// known-heavy main-actor block.
    @discardableResult
    static func trace<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        shared.begin(label)
        defer { shared.end(label) }
        return try body()
    }

    private func breadcrumbDescription() -> String {
        lock.lock()
        let open = openBreadcrumbs
        let render = pendingRenderLabel
        let renderAt = pendingRenderAt
        let stage = mainRunLoopStage
        lock.unlock()
        let now = CFAbsoluteTimeGetCurrent()
        var parts = open.map { "\($0.label) (open \(Int(($0.at.distance(to: now)) * 1000))ms)" }
        if let render {
            parts.append("rendering after \(render) (\(Int((renderAt.distance(to: now)) * 1000))ms ago)")
        }
        parts.append("runloop=\(stage)")
        return parts.joined(separator: " < ")
    }

    // MARK: Main run loop attribution
    //
    // Why breadcrumbs alone read "none" in session8: every one of our own
    // publishes completes in 0 ms (the [PUBLISH] lines prove it) and the cost
    // lands LATER, inside SwiftUI's invalidation and the Core Animation commit
    // for that run loop turn, which no `begin`/`end` pair around the assignment
    // can cover. A main run loop observer closes that gap: `notePublish` opens a
    // breadcrumb that the observer clears at the next `beforeWaiting`, so a hang
    // during the render pass that a publish caused is attributed to that
    // publish, and the observer also records which run loop stage main was in.
    private var runLoopObserver: CFRunLoopObserver?
    private var pendingRenderLabel: String?
    private var pendingRenderAt: CFAbsoluteTime = 0

    /// Call right after any `@Published` write big enough to matter. The label
    /// stays attached until the run loop goes idle again.
    func notePublish(_ label: String) {
        GuideSignposts.signposter.emitEvent("notePublish", "\(label, privacy: .public)")
        lock.lock()
        pendingRenderLabel = label
        pendingRenderAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    private func installRunLoopObserver() {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            guard let self else { return }
            self.lock.lock()
            let label = self.pendingRenderLabel
            if activity == .beforeWaiting {
                // The turn that followed the publish has finished.
                self.pendingRenderLabel = nil
                self.mainRunLoopStage = "idle"
            } else {
                self.mainRunLoopStage = "working"
            }
            self.lock.unlock()
            // Direct turn timing (2026-09-12). The 250ms ping under-reported:
            // it runs on a utility queue and measures from the moment it
            // actually got CPU, so a block that also starved the watchdog
            // thread is invisible, and session11 showed 1.5-2.0s CADisplayLink
            // frames with no matching [HANG]. The run loop observer runs ON
            // main and cannot be starved by main's own work, so a long layout /
            // focus / commit turn is always reported, and named when a publish
            // label is still attached.
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .beforeWaiting {
                let start = self.turnStart
                self.turnStart = 0
                if start > 0 {
                    let ms = Int((now - start) * 1000)
                    if ms >= 100 {
                        #if os(iOS)
                        // Name the scroll-chrome flip when one ran just
                        // before this turn: that is what the iPhone flick
                        // hiccup looked like (Logan 2026-09-16).
                        let chrome = ChromeEventTrace.hangContext(now: now)
                        #else
                        let chrome = ""
                        #endif
                        debugLog("[HANG] main runloop turn \(ms)ms\(label.map { " after \($0)" } ?? "")\(chrome)")
                    }
                    // Hand the closed turn to the sampling profiler, which is
                    // already holding the stacks it sampled during it.
                    #if arch(arm64)
                    MainThreadProfiler.shared.noteTurnEnd(ms: ms, label: label.map { "after \($0)" })
                    #endif
                }
            } else {
                self.turnStart = now
                #if arch(arm64)
                MainThreadProfiler.shared.noteTurnStart(now)
                #endif
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        runLoopObserver = observer
        // Same gate as every other watchdog output: nothing is created unless
        // Developer Settings > Debug Logging is on.
        #if arch(arm64)
        MainThreadProfiler.shared.startIfEnabled()
        #endif
    }

    private var mainRunLoopStage = "unknown"
    /// Set at afterWaiting, read at beforeWaiting. Main-thread only.
    private var turnStart: CFAbsoluteTime = 0

    // MARK: Detection

    func start() {
        guard !started else { return }
        started = true
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        // Leeway keeps the timer from waking the CPU on its own schedule.
        t.schedule(deadline: .now() + 2, repeating: 0.25, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.ping() }
        t.resume()
        timer = t
        DispatchQueue.main.async { [weak self] in self?.installRunLoopObserver() }
        debugLog("[HANG] detector armed: main-thread pings every 250ms, reporting blocks > \(Int(Self.hangThreshold * 1000))ms")
    }

    private var pingCount = 0

    private func ping() {
        pingCount += 1
        let start = CFAbsoluteTimeGetCurrent()
        // Snapshot the breadcrumbs BEFORE the ping: whatever is open now is
        // what the main thread is (or is about to be) busy with.
        let crumbsAtStart = breadcrumbDescription()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { sem.signal() }
        // No timeout: a 30 s freeze must be reported as 30 s, not as ">5 s".
        sem.wait()
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        guard elapsed > Self.hangThreshold else { return }
        let ms = Int(elapsed * 1000)
        debugLog("[HANG] main thread blocked \(ms)ms (ping#\(pingCount), breadcrumbs: \(crumbsAtStart))")
        if elapsed > Self.freezeThreshold { logMainThreadBacktrace(afterMs: ms) }
    }

    /// Written on main, read on the watchdog thread behind the semaphore
    /// handshake below, so the unchecked access is ordered.
    nonisolated(unsafe) static var lastStackTrace: [String] = []

    private func logMainThreadBacktrace(afterMs: Int) {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            MainThreadWatchdog.lastStackTrace = Thread.callStackSymbols
            sem.signal()
        }
        let trace = sem.wait(timeout: .now() + 2.0) == .success ? MainThreadWatchdog.lastStackTrace : []
        guard !trace.isEmpty else {
            debugLog("[HANG] main thread still blocked after \(afterMs)ms, no stack captured")
            return
        }
        // Post-unblock snapshot: the offending frame is usually still on the
        // stack when the block is a long synchronous loop.
        for (i, frame) in trace.prefix(12).enumerated() {
            debugLog("[HANG]   \(i): \(frame)")
        }
    }
}

#if os(iOS)
/// Process-wide holder for the interface-orientation mask the app reports
/// to UIKit, plus the helper that drives an actual rotation (issue #38).
///
/// The app stays portrait on iPhone so browse / guide / settings never
/// rotate; ONLY the video player widens the mask to landscape while the
/// user holds fullscreen, and exiting restores the natural orientation.
/// iPad keeps its free rotation. `requestGeometryUpdate` alone cannot
/// override an engaged rotation lock: iOS clamps the requested geometry to
/// what the scene reports from `supportedInterfaceOrientationsFor`, so the
/// AppDelegate reports `mask` and `apply` updates it before rotating.
@MainActor
enum AppOrientationLock {
    /// App Behaviors > Auto-Rotate (Logan 2026-08-07). Default ON keeps
    /// the shipped follow-the-device behavior; OFF freezes the interface
    /// (portrait on iPhone, current orientation on iPad so a landscape-
    /// mounted iPad doesn't snap sideways). Device-local like the other
    /// appBehaviors* keys. The player's fullscreen button still forces
    /// landscape either way - it pins `.landscape` above this base.
    static let autoRotateKey = "appBehaviorsAutoRotate"
    static var autoRotateEnabled: Bool {
        UserDefaults.standard.object(forKey: autoRotateKey) as? Bool ?? true
    }

    /// Mask when nothing is forcing landscape.
    static var base: UIInterfaceOrientationMask {
        // iPad free-rotates. iPhone allows device-driven rotation (portrait
        // + both landscapes) so the player follows the device again. Before
        // #38 there was no AppDelegate mask, so the Info.plist orientations
        // governed and the app auto-rotated; returning `.portrait` here
        // pinned it portrait and killed auto-rotate. `.allButUpsideDown`
        // restores it; the force-landscape toggle still pins `.landscape`.
        if UIDevice.current.userInterfaceIdiom == .pad {
            guard !autoRotateEnabled else { return .all }
            return frozenMask ?? preForceMask ?? currentInterfaceOrientationMask ?? .all
        }
        // Off freezes the orientation the phone was in when the toggle was
        // turned off (owner decision 2026-10-02, matching iPad and Android),
        // not portrait. `frozenMask` is captured by `refreshBase` at that
        // moment so a fullscreen player releasing landscape returns to the
        // frozen orientation rather than reading the player's own.
        guard !autoRotateEnabled else { return .allButUpsideDown }
        // GH #99: never read the scene's CURRENT orientation here. With
        // Auto Rotate off and no toggle this launch (frozenMask nil), the
        // release after a forced landscape read the scene while it was
        // still landscape, so base became .landscapeLeft/Right and the
        // home screen stayed landscape for good. Use the orientation the
        // force started from, else portrait.
        return frozenMask ?? preForceMask ?? .portrait
    }

    /// GH #99: the at-rest orientation captured the moment the player
    /// forced landscape, so the release returns to it (Auto Rotate off).
    private static var preForceMask: UIInterfaceOrientationMask?

    /// The orientation Auto-Rotate was turned off in; nil while it is on or
    /// before any toggle this launch (then the launch orientation applies).
    private static var frozenMask: UIInterfaceOrientationMask?

    /// The foreground scene's current orientation as a single-orientation
    /// mask, for the frozen-iPad case. Nil before any scene is live.
    private static var currentInterfaceOrientationMask: UIInterfaceOrientationMask? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        switch scene?.interfaceOrientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }

    /// The mask UIKit honors. Seeded to `.portrait` and corrected for the
    /// running idiom by `syncBase()` at launch; thereafter written only by
    /// `apply`. Read by the AppDelegate on the main thread.
    static var mask: UIInterfaceOrientationMask = .portrait

    /// True while the player is forcing landscape (chrome reads this to pick
    /// its icon, so there is a single source of truth).
    static var isForcingLandscape: Bool { mask == .landscape }

    /// Set the at-rest mask for the current idiom. Called once at launch so
    /// iPad starts free-rotating while iPhone starts portrait.
    static func syncBase() {
        if !isForcingLandscape { mask = base }
    }

    /// Force the player into landscape, or release back to `base`. Updates
    /// the reported mask, then asks the active scene to rotate.
    static func apply(landscape: Bool, reason: String = "toggle") {
        if landscape, !isForcingLandscape {
            // Capture the at-rest orientation before we rotate away
            // (iPhone at rest with Auto Rotate off is portrait unless the
            // toggle froze another orientation, which frozenMask holds).
            preForceMask = UIDevice.current.userInterfaceIdiom == .phone
                ? .portrait : (currentInterfaceOrientationMask ?? .all)
        }
        let target: UIInterfaceOrientationMask = landscape ? .landscape : base
        debugLog("[ORIENT] lock=\(landscape ? "landscape" : "released(\(describe(target)))") reason=\(reason) autoRotate=\(autoRotateEnabled)")
        mask = target
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            debugLog("🔄 [Orientation] requestGeometryUpdate(landscape=\(landscape)) error=\(error.localizedDescription)")
        }
        // Re-query supportedInterfaceOrientations so the new mask is honored
        // immediately, notably when releasing back to portrait (no pending
        // geometry change would otherwise trigger the re-query).
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        // A rotation under the full-screen player must not bring the tab
        // bar back (MrDynamo 2026-10-15).
        TabBarCollapseState.shared.reassertPlayerHideAcrossTransition(reason: "rotate")
    }

    /// Teardown convenience: always return to the natural orientation.
    static func release(reason: String = "teardown") {
        guard isForcingLandscape else { return }
        apply(landscape: false, reason: reason)
    }

    private static func describe(_ m: UIInterfaceOrientationMask) -> String {
        switch m {
        case .portrait: return "portrait"
        case .landscape: return "landscape"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        case .allButUpsideDown: return "allButUpsideDown"
        case .all: return "all"
        default: return "mask\(m.rawValue)"
        }
    }

    /// Re-evaluate the at-rest mask after the Auto-Rotate toggle changes.
    /// No-op while the player is forcing landscape - the release path
    /// re-reads `base` and lands on the fresh setting anyway.
    static func refreshBase() {
        frozenMask = autoRotateEnabled ? nil : currentInterfaceOrientationMask
        guard !isForcingLandscape else { return }
        mask = base
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

/// Minimal application delegate that exists only to report the dynamic
/// orientation mask above (issue #38). The phone UI's CarPlay support uses
/// a separate *scene* delegate; this is the *application* delegate and the
/// two coexist.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // UIKit invokes delegate methods on the main thread, so it is safe to
        // assume the isolation and seed the at-rest mask for this idiom.
        MainActor.assumeIsolated {
            AppOrientationLock.syncBase()
            // Google Cast sender (GH #33): initialise GCKCastContext once at
            // launch so GCKUICastButton can discover the Android TV receiver.
            // iOS-only; the whole controller is #if os(iOS).
            AerioCastController.shared.start()
            // Companion remote (GH #33 second-screen): passive mDNS browse for
            // open AerioTV Android TV apps, app-lifetime. Chrome-scoped
            // discovery churned the browse on every chrome show (Android
            // device test) -- app scope is the cheap, stable choice.
            CompanionClient.shared.startDiscovery()
            // Lock-screen / Control Center controls while controlling a TV.
            CompanionNowPlaying.shared.start()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { AppOrientationLock.mask }
    }
}
#endif

@main
struct AerioApp: App {
    #if os(iOS)
    // Issue #38: report AppOrientationLock.mask so the player's fullscreen
    // button can force landscape even under an engaged rotation lock.
    // Coexists with the CarPlay scene delegate (a scene delegate, not this
    // application delegate).
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    /// Settings > Appearance > Text Size. Injected at the root so every
    /// `.scaledFont` call site (sheets and covers included) updates live.
    @AppStorage(TextScale.key) private var textScale: Double = TextScale.defaultValue
    /// Settings > Appearance > Subtext Size and Text Contrast, injected the
    /// same way. Contrast colors also re-render through ThemeManager.
    @AppStorage(SubtextScale.key) private var subtextScale: Double = SubtextScale.defaultValue
    /// Settings > Appearance > "Rounded corners in List view" and
    /// "Rounded corners in Guide view" (split from one toggle, Logan
    /// 2026-09-16). Injected app-wide so every logo and program-art slot
    /// re-clips live.
    @KeyedAppStorage(LogoCorners.listKey) private var roundedLogoCorners: Bool = LogoCorners.listDefault
    @KeyedAppStorage(LogoCorners.guideKey) private var roundedGuideCorners: Bool = LogoCorners.guideDefault
    @AppStorage(TextContrast.key) private var textContrast: Double = TextContrast.defaultValue

    /// Owned explicitly (vs. letting `.modelContainer(for:)` auto-
    /// build it) so we can fire an eager warmup fetch off-main at
    /// launch. On the torture playlist the EPGProgram store has
    /// ~97k rows; SQLite's first-use schema validation + page-cache
    /// warmup can cost 2-3 seconds on iPad, and without this eager
    /// hit the cost lands on the MainActor the first time
    /// `ChannelStore.load` or `@Query var servers` touches the
    /// context, producing a ~3.4s ping#3 hang on warm relaunch.
    /// The warmup fetch runs off main (own `ModelContext`) so by
    /// the time UI code touches the shared context, SQLite is
    /// already open and hot.
    let sharedModelContainer: ModelContainer

    /// Process-wide handle to the SwiftData container so non-SwiftUI scenes
    /// (the CarPlay scene) can fetch saved servers when the phone UI scene
    /// has not run. Set once in init; read on the main thread thereafter.
    nonisolated(unsafe) static var sharedContainer: ModelContainer?

    init() {
        // About page "Last Updated": note this launch's version, build and
        // bundle date; a change since the previous launch is an update.
        DeviceInfo.recordLaunch()
        // Profiles: the request overlay (the active profile's API key) is in place before any load.
        _ = ProfileManager.shared
        // Carries a pre-split "Rounded corners on logos and artwork" choice
        // into the List key before any view reads it, so nobody's current
        // setting changes (Logan 2026-09-16).
        LogoCorners.migrateLegacyKeyIfNeeded()
        // Launch-argument twin of the aerio://settings/<page> deep link,
        // for the tvOS Simulator (where `simctl openurl` raises an
        // undismissable confirmation) and for any headless run:
        //   -settingsPage <page>  /  AERIO_SETTINGS_PAGE=<page>
        // Parked here, before any view mounts, so it behaves exactly like
        // a cold-launch URL. All configurations; a no-op without it.
        Task { @MainActor in
            SettingsDeepLink.applyLaunchArgumentIfPresent()
        }
        #if DEBUG
        // Test-harness hooks, DEBUG builds only. Both read standard
        // launch arguments (UserDefaults maps "-key value" args).
        //
        // -tmdbAPIKeyOverride <key>: writes the supplied key into the
        // SAME keychain slot the Settings field uses, so automated
        // device runs can exercise the TMDB suite without driving the
        // on-screen keyboard. The key itself is never logged.
        if let key = UserDefaults.standard.string(forKey: "tmdbAPIKeyOverride"),
           !key.isEmpty {
            TMDBPosters.saveAPIKey(key)
            debugLog("🎬 TMDB key override applied from launch argument (length \(key.count))")
        }
        // -debugYouTubeProbe <videoKey>: after the UI settles, probe
        // whether the tvOS YouTube app accepts a deep link (parity
        // dossier P3 item 12). Logs canOpenURL plus the open() result
        // for both the youtube:// scheme and the https universal link.
        if let probeKey = UserDefaults.standard.string(forKey: "debugYouTubeProbe"),
           !probeKey.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                if let deep = URL(string: "youtube://watch?v=\(probeKey)") {
                    debugLog("[YT-PROBE] canOpen(youtube://) = \(UIApplication.shared.canOpenURL(deep))")
                    // Log the attempt BEFORE calling open: if YouTube comes
                    // foreground, this app suspends and a post-open write can
                    // be lost, hiding the result.
                    debugLog("[YT-PROBE] attempting open(youtube://watch?v=...)")
                    UIApplication.shared.open(deep) { ok in
                        debugLog("[YT-PROBE] open(youtube://watch?v=...) -> \(ok)")
                    }
                }
                try? await Task.sleep(for: .seconds(8))
                if let universal = URL(string: "https://www.youtube.com/watch?v=\(probeKey)") {
                    debugLog("[YT-PROBE] attempting open(https universal link)")
                    UIApplication.shared.open(universal) { ok in
                        debugLog("[YT-PROBE] open(https universal link) -> \(ok)")
                    }
                }
            }
        }
        #endif

        // Artwork comes from CDNs that send long cache lifetimes (TMDB,
        // provider poster hosts); the system default HTTP cache is a few
        // megabytes and evicts within one scroll, so every launch re-pulled
        // every poster. A bounded disk cache (purgeable by the OS) keeps a
        // second launch to almost no image traffic (Logan 2026-09-04).
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024,
                                   diskCapacity: 400 * 1024 * 1024)

        // Ensure the Application Support directory exists before SwiftData/CoreData
        // tries to create the SQLite store there. On a fresh install the directory
        // may not exist, causing noisy (but auto-recovered) CoreData errors.
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            if !fm.fileExists(atPath: appSupport.path) {
                try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
            }
        }

        // Build the shared container explicitly so we can warm it.
        let schema = Schema([
            ServerConnection.self,
            ChannelGroup.self,
            Channel.self,
            EPGProgram.self,
            M3UPlaylist.self,
            EPGSource.self,
            WatchProgress.self,
            WatchlistEntry.self,
            Recording.self
        ])
        do {
            self.sharedModelContainer = try ModelContainer(for: schema)
            // Expose the container so the CarPlay scene can fetch servers
            // and hydrate channels without the phone UI scene running.
            Self.sharedContainer = self.sharedModelContainer
            // Rejected-key gate: the playlist lookup is in place before the
            // first launch-time API call can 401 (measured 2026-11-10: the
            // channel load starts before RootView appears).
            DispatcharrKeyBroker.install(container: self.sharedModelContainer)
            // Held or keyless profile addresses: refused before the first load.
            ProfileManager.shared.registerRefusedAddresses()
            // The launch PIN gate: armed before any view or prompt, in its own
            // window above every alert and sheet (LaunchLockWindow).
            ProfileManager.shared.armLaunchGate()
            LaunchLockWindow.shared.install()
        } catch {
            fatalError("Could not initialize ModelContainer: \(error)")
        }

        #if os(tvOS)
        // Group selector seed (Logan 2026-09-18). Runs here, in App.init,
        // because it must land before anything reads
        // `RemoteControlStore.shared`. Synchronous on purpose: two tiny
        // count fetches on an already-open container, and getting it wrong
        // by one launch would move an existing user off pills.
        do {
            let seedContext = ModelContext(self.sharedModelContainer)
            let serverCount = (try? seedContext.fetchCount(FetchDescriptor<ServerConnection>())) ?? 0
            let playlistCount = (try? seedContext.fetchCount(FetchDescriptor<M3UPlaylist>())) ?? 0
            RemoteControlStore.seedGroupSelectorIfNeeded(
                hasAnyPlaylist: serverCount > 0 || playlistCount > 0
            )
        }
        #endif

        // Recording locations survive a container move (RecordingPathRules),
        // before any view reads a recording's file.
        RecordingCoordinator.migrateStoredRecordingPaths(container: self.sharedModelContainer)

        // No capture survives a relaunch: an on-device recording still marked
        // recording is finished now (interrupted), before any view shows it.
        RecordingCoordinator.shared.finishInterruptedRecordings(
            in: ModelContext(self.sharedModelContainer), trigger: "launch")
        // Then every recording file with no row gets one, so none is left
        // on the device with no way to play or delete it.
        RecordingCoordinator.adoptOrphanRecordingFiles(container: self.sharedModelContainer)

        // Fire a throwaway fetch off main to force SQLite open +
        // schema validation off the critical path. Uses a fresh
        // background `ModelContext`, never touches MainActor.
        // `ServerConnection` is a tiny table so the fetch itself
        // costs microseconds, the expensive work is in what
        // SwiftData does around it on first access.
        let containerRef = self.sharedModelContainer
        Task.detached(priority: .userInitiated) {
            let start = CFAbsoluteTimeGetCurrent()
            let ctx = ModelContext(containerRef)
            _ = try? ctx.fetch(FetchDescriptor<ServerConnection>())
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            debugLog("🗄️ SwiftData warmup fetch: \(elapsed)ms (off-main)")
        }

        // Live Rewind launch sweep: buffered video dies an hour after
        // its session ends, which usually elapses while the app isn't
        // running - so the reaper must run at launch, not only during
        // sessions (user clarification 2026-07-11).
        LiveRewindEngine.shared.startupSweep()
        RewindExitSweep.install()
    }

    var body: some Scene {
        WindowGroup {
            AppEntryView()
                .environmentObject(ThemeManager.shared)
                // One app-wide surface for "Dispatcharr refused that, and
                // here is exactly why". Raised from action helpers deep in
                // the DVR paths that have no view of their own; before
                // this, a denied delete or schedule was a silent no-op.
                .modifier(DispatcharrPermissionNoticeAlert())
                #if os(iOS)
                // Set up a TV (docs/DeviceSetupHandoff.md): one discovery for
                // the dock card and the Settings banner, and the aeriotv://setup
                // link from the system camera.
                .modifier(SetupHandoffRoot())
                #endif
                .aerioTextScaleRoot(textScale)
                .aerioSecondaryTextRoot(subtextScale: subtextScale, contrast: textContrast)
                .aerioLogoCornersRoot(list: roundedLogoCorners, guide: roundedGuideCorners)
                // GH #33: this Apple TV is a companion HOST -- advertise
                // _aeriotv._tcp + run the WS server so an iPhone or Android
                // phone can control it. Overlay shows the pairing code on the
                // TV during pairing. iOS is a client, not a host (no-op there).
                #if os(tvOS)
                .overlay { CompanionPairingOverlay() }
                .task { CompanionHost.shared.start() }
                #endif
                .onAppear {
                    DebugLogger.shared.logLifecycle("App launched")
                    #if os(tvOS)
                    // App-wide focus + remote press trace (Logan 2026-09-04:
                    // "have the tracer everywhere"). Stays on for the
                    // process lifetime; every screen's [FOCUS]/[PRESS]
                    // hops land in the debug log.
                    TVFocusTracer.shared.start()
                    #endif
                    // Every session opens with the device/build/connection
                    // block, not just the one where logging was enabled.
                    DebugLogger.shared.logSessionStart()
                    // Permanent, not DEBUG-only: the hang lines are the only
                    // record of a stall in a field log (Logan 2026-09-12).
                    MainThreadWatchdog.shared.start()
                    // Playback diagnostics, memory-warning subscriber
                    // logs a snapshot of tile state + process metrics
                    // when iOS sends a pressure notification. Runs in
                    // both DEBUG and release so feedback reports have
                    // the same signal as developer loops.
                    #if canImport(UIKit)
                    PlaybackDiagnostics.installMemoryWarningHook()
                    #endif
                    #if os(tvOS) && DEBUG
                    // HDR prototype (feature/hdr-metal): headless-driveable
                    // autorun. A marker file pushed into Library/Caches via
                    // devicectl triggers the Metal HDR test screen without
                    // any remote input. Debug builds only; no-op when the
                    // marker is absent.
                    MetalHDRAutoRun.checkAndRun()
                    #endif
                }
                // Settings deep link (all platforms, all configurations):
                //   aerio://settings            → Settings root
                //   aerio://settings/<page>     → that Settings page
                // Used by the automated screenshot runs via
                // `xcrun simctl openurl`. Inert unless such a URL arrives,
                // and it never swallows the Top Shelf links below (those
                // use different hosts and are handled by their own
                // .onOpenURL on tvOS).
                .onOpenURL { url in
                    guard url.scheme == "aerio" else { return }
                    if SettingsDeepLink.handle(url) {
                        debugLog("🔗 Settings deep link: \(url.absoluteString)")
                    }
                }
                // Channel links on every platform (README "Deep links"):
                //   aeriotv://channel/<id>   any documented id form
                //   aerio://channel/<id>     the older form the Top Shelf writes
                // ChannelLinkInbox holds the link until channels are here and
                // nothing holds it (start screen, launch PIN, profile picker,
                // profile switch); ChannelListView resolves and plays it.
                .onOpenURL { url in
                    guard let link = ChannelLink.id(from: url) else { return }
                    ChannelLinkInbox.shared.open(link)
                }
                #if os(tvOS)
                .onOpenURL { url in
                    // Top Shelf VOD links:
                    //   aerio://vod/movie/<movieID>     → navigate to movie detail
                    //   aerio://vod/series/<seriesID>   → navigate to series detail
                    //
                    // We set UserDefaults (so a cold launch can pick up the
                    // deep link on first onAppear) AND post a notification (so
                    // a warm launch where the app is already in memory can
                    // react immediately without waiting for an onAppear that
                    // will never come).
                    guard url.scheme == "aerio", url.host == "vod" else { return }
                    debugLog("🔗 Deep link received: \(url.absoluteString)")
                    switch url.host {
                    case "vod":
                        // pathComponents for "aerio://vod/movie/abc" is
                        // ["/", "movie", "abc"]. Strip leading "/" separators.
                        let parts = url.pathComponents.filter { $0 != "/" }
                        guard parts.count >= 2 else { return }
                        let vodType = parts[0]   // "movie" or "series"
                        let vodID = parts[1]
                        let targetTab = (vodType == "series") ? "launchOnSeries" : "launchOnMovies"
                        UserDefaults.standard.set(vodID, forKey: "launchVODID")
                        UserDefaults.standard.set(vodType, forKey: "launchVODType")
                        UserDefaults.standard.set(true, forKey: targetTab)
                        NotificationCenter.default.post(
                            name: .aerioOpenVOD,
                            object: nil,
                            userInfo: ["vodID": vodID, "vodType": vodType]
                        )
                    default:
                        break
                    }
                }
                #endif
        }
        .modelContainer(sharedModelContainer)
        #if os(iOS)
        // iPad keyboard shortcuts for the multiview grid. No-ops on
        // tvOS (no keyboard) and on iPhone (multiview excluded). The
        // commands are always installed but each one guards on
        // `PlayerSession.shared.mode == .multiview` so a hotkey press
        // during single playback or guide browsing does nothing.
        //
        // Shortcuts (plan Phase 7):
        //  ⌘1..⌘9 , take audio of tile N (1-indexed)
        //  ⌘W    , exit multiview (clean teardown, stops playback)
        //  ⌘N    , open the add-channel sheet
        //  ⌘F    , toggle fullscreen-in-grid on the audio tile
        //
        // The add-sheet and fullscreen toggle use the same store APIs
        // as the on-screen buttons, so behavior stays consistent with
        // tap/click.
        .commands {
            MultiviewCommands()
        }
        #endif
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                DebugLogger.shared.logLifecycle("Scene → active (foreground)")
                #if os(tvOS)
                // GH #33: tvOS cancels the companion host's NWListener on
                // suspend and start() alone won't revive it (started guard) --
                // re-assert the _aeriotv._tcp advert on every foreground.
                CompanionHost.shared.ensureRunning()
                #endif
                #if os(iOS)
                // GH #33: the companion browse can die while suspended (its
                // .failed only lands on resume); re-assert so the Control-TV
                // button never shows a frozen device list.
                CompanionClient.shared.ensureDiscovery()
                // AirPlay (2026-09-21 rebuild): one launch-window route
                // probe, and process-wide route observation so an AirPlay
                // output picked before any channel shows the idle card.
                AirPlayReceiverResolver.shared.probeRoutesAtLaunch()
                AirPlayMonitor.shared.startObservingRoutes()
                RemoteSessionNowPlaying.startObserving()
                #endif
                // Start iCloud sync if enabled (pull happens during EPG loading)
                SyncManager.shared.startObserving()
                // Dispatcharr Sync: foreground pull (5 minutes since the last one).
                DispatcharrSyncManager.shared.onForeground()
                // A held (rejected) API key re-checks itself while the app is
                // in the foreground: timer on, plus one probe now.
                DispatcharrKeyRecheck.shared.onForeground()
                // Re-probe LAN on every foreground transition, covers
                // the "user took the Apple TV / iPad / Mac to a
                // different network and came back" case that the
                // launch-only probe missed. `reprobe()` reuses the
                // candidate snapshot from the most recent
                // `probe(servers:)` call, so no modelContext access
                // is required here. v1.6.8: now runs on iOS too,
                // not just tvOS, see TVLANProbe header.
                TVLANProbe.shared.reprobe()
                // v1.7.x: Direct Connect session warmup. Refresh the
                // JWT access token (or re-login from Keychain
                // credentials) for every Dispatcharr Direct Connect
                // server so foreground requests land with a fresh
                // Bearer header instead of relying on the api_key
                // fallback. Best-effort: errors logged but never
                // surfaced; the fallback keeps the app functional.
                Self.warmupDirectConnectSessions(in: sharedModelContainer.mainContext)
            case .inactive:    DebugLogger.shared.logLifecycle("Scene → inactive")
            case .background:
                DebugLogger.shared.logLifecycle("Scene → background")
                #if os(iOS)
                // Incident 2026-09-25: a cast was suspended ~2 min after
                // backgrounding with the keepalive nominally "running";
                // record what iOS will judge background audio by.
                BackgroundKeepalive.logBackgroundEntry()
                #endif
                // Flush any pending debounced iCloud pushes before the OS
                // suspends us. Without this, preference changes (favorites,
                // theme, etc.) made in the last 60 seconds get dropped when
                // the user force-closes the app, the push is still sitting
                // on the main queue waiting out its asyncAfter debounce. See
                // GitHub issue #2. Only a pending local change is sent: an
                // unconditional push used to re-stamp unchanged (possibly
                // stale) data as newest on every trip to the background.
                SyncManager.shared.flushPendingPreferences()
                // Dispatcharr Sync: send queued writes now (Android onStop flush).
                DispatcharrSyncManager.shared.onBackground()
                DispatcharrKeyRecheck.shared.onBackground()
                #if os(tvOS)
                // Stop playback so audio doesn't continue in the background.
                // tvOS has no PiP or background audio entitlement for IPTV streams.
                //
                // Previously posted `.stopPlaybackForBackground` which HomeView
                // handled via `nowPlaying.stop()`, that path only stopped the
                // NowPlayingManager's single-stream state and left MultiviewStore
                // tiles running, so multiview audio kept playing after a Home-press
                // (user-reported regression; reproduces on both single and
                // multiview on Apple TV).
                //
                // Fire the notification AND directly call `PlayerSession.exit()`
                // the unified teardown path that resets MultiviewStore, flips
                // mode to `.idle`, clears NowPlayingInfoCenter, and stops the
                // single-stream NowPlayingManager. The notification is kept so any
                // other listeners (e.g., HomeView) still get a chance to tear down
                // their own state cleanly before PlayerSession wipes the shared
                // stores.
                NotificationCenter.default.post(name: .stopPlaybackForBackground, object: nil)
                Task { @MainActor in
                    PlayerSession.shared.exit()
                }
                #endif
                // Stop all active local recordings, iOS suspends URLSession
                // data tasks within ~30s of backgrounding, so the recording
                // would fail silently. Better to stop cleanly. The model
                // context update happens inside RootView's own onChange.
                Task { @MainActor in
                    RecordingCoordinator.shared.stopAllSessionsOnBackground(
                        modelContext: sharedModelContainer.mainContext)
                }
            @unknown default:  break
            }
        }
    }

    // MARK: - Direct Connect session warmup

    /// v1.7.x: refresh JWT access tokens for every Dispatcharr Direct
    /// Connect server. Fired from the scene-phase `.active` transition
    /// (covers cold launch, foreground resume, and the user picking
    /// our app back up after multitasking elsewhere).
    ///
    /// Strategy per server:
    ///   - If a refresh token is cached in `DispatcharrTokenStore`,
    ///     try `/api/accounts/token/refresh/`. On success, swap in
    ///     the new access token (refresh stays the same, Dispatcharr
    ///     does not rotate it).
    ///   - On `.refreshExpired` (24h+ idle session), clear the cache
    ///     entry and fall through to a fresh login.
    ///   - Fresh login uses the username + password persisted in the
    ///     Keychain. Both must be present; missing credentials skip
    ///     this server (the api_key fallback in `authHeaders` covers
    ///     subsequent requests).
    ///
    /// All work is best-effort: failures are logged but never
    /// surfaced. Fires in a detached Task so the scene-phase handler
    /// returns immediately and the user doesn't see any UI lag.
    @MainActor
    static func warmupDirectConnectSessions(in context: ModelContext) {
        // v1.7.x crash fix: previously this used a `#Predicate`
        // expression against `$0.type.rawValue`, but SwiftData's
        // predicate validator can't introspect a `String`-raw enum
        // through `.rawValue` and crashes at fetch time with
        // "Failed to validate \ServerConnection.type.rawValue
        // because rawValue is not a member of ServerType".
        // Workaround: fetch every server and filter in Swift.
        // The cost is negligible (a typical user has 1-3 servers)
        // and the resulting code is straightforward.
        let descriptor = FetchDescriptor<ServerConnection>()
        guard let allServers = try? context.fetch(descriptor),
              !allServers.isEmpty else { return }
        // ACTIVE SERVER ONLY (Logan 2026-09-16: inactive server
        // 192.168.50.163 polled every 2 minutes). This warmup used to log
        // in to EVERY saved Dispatcharr server at launch, so a saved but
        // inactive playlist got a JWT request (and a timeout) on every cold
        // start. Only the active playlist can issue requests that need a
        // warm token. "Test Connection" and credential validation still
        // target their own named server.
        let dispatcharrServers = allServers.filter { $0.type == .dispatcharrAPI }
        let servers: [ServerConnection]
        if let active = dispatcharrServers.first(where: { $0.isActive }) {
            servers = [active]
        } else if allServers.allSatisfy({ !$0.isActive }), let first = dispatcharrServers.first {
            servers = [first]
        } else {
            servers = []
        }
        guard !servers.isEmpty else { return }

        // Build per-server credential snapshots on main (Keychain
        // reads are thread-safe but ServerConnection is a SwiftData
        // @Model, pluck the values here, hand the primitives off
        // to the detached Task below).
        struct WarmupTarget: Sendable {
            let id: UUID
            let baseURL: String
            let username: String
            let password: String
            let userAgent: String
        }
        let targets: [WarmupTarget] = servers.compactMap { server in
            guard server.dispatcharrCredentialType == .usernamePassword else { return nil }
            // The saved password only to a proven address (StoredSecretRules).
            guard ProfileManager.shared.mayUseStoredSecret(server.id.uuidString, target: server.effectiveBaseURL) else {
                ProfileManager.shared.noteStoredSecretRefused(server.id.uuidString, .launchWarmup)
                return nil
            }
            return WarmupTarget(
                id: server.id,
                baseURL: server.effectiveBaseURL,
                username: server.username,
                password: server.effectivePassword,
                userAgent: server.effectiveUserAgent
            )
        }
        guard !targets.isEmpty else { return }

        Task.detached(priority: .utility) {
            for target in targets {
                await DispatcharrTokenStore.shared.warmup(
                    serverID: target.id,
                    baseURL: target.baseURL,
                    username: target.username,
                    password: target.password,
                    userAgent: target.userAgent
                )
            }
        }
    }
}

// MARK: - LAN Probe (cross-platform)
//
// History:
//   • Originally tvOS-only because tvOS doesn't expose a Wi-Fi SSID
//     API, we fell back to "can we reach the configured localURL?"
//     as the LAN detection signal.
//   • v1.6.8: promoted to iOS / iPadOS / Mac Catalyst as well.
//   • Later: SSID / location / Wi-Fi-info detection was removed
//     entirely. The probe is now the SOLE decider on every platform:
//     if a HEAD on the local URL succeeds, we're on the LAN, period.
//     This is network-medium-agnostic (Ethernet, Wi-Fi, VPN-bypass)
//     and requires no location permission or Wi-Fi-info entitlement.
//
// The class name (`TVLANProbe`) is kept to avoid touching every call
// site; the legacy "tvosLANDetected" UserDefaults key is likewise
// preserved so existing installs don't lose their last-known LAN
// state across the update.
//
// `ServerConnection.isOnLANNetwork` reads this probe's result and
// nothing else, it is the only LAN signal on all platforms.
//
// Reliability hardening (v1.6.7):
//
//   1. Retry: a single HEAD request can lose to transient DNS/ARP
//      flakiness on first boot (the router's ARP cache doesn't yet
//      know the Apple TV's MAC). Up to 3 attempts with a 500ms delay
//      between, first success wins.
//
//   2. Re-probe on foreground: old behaviour only probed at app
//      launch and on servers.count change, which missed the
//      "travel" case where a user takes a MacBook / Apple TV to a
//      friend's place and comes back. Now `scenePhase == .active`
//      fires a re-probe.
//
//   3. Re-probe on network change: `NWPathMonitor` transitions to
//      `.satisfied` (debounced 200ms to coalesce reconnect storms)
//      also trigger a re-probe. Covers Ethernet plug-in mid-session
//      and Wi-Fi handoff between access points.
//
//   4. Rich result metadata: UI can surface the last-probed host,
//      latency, and timestamp so users on a tvOS Settings screen
//      can see "last checked 5 min ago, 42 ms" without guessing.
//      Persisted to UserDefaults for cold-launch read-before-probe.
//
// The class is an `ObservableObject` singleton so `ServerDetailView`
// can `@ObservedObject` it to drive the "Refresh LAN Detection"
// button state + the last-probe labels. Callers remain
// `TVLANProbe.shared.probe(servers:)`, the old static call sites
// in `RootView.onAppear` + `onChange(servers.count)` are updated to
// the new form.
@MainActor
final class TVLANProbe: ObservableObject {
    static let shared = TVLANProbe()

    // MARK: Published state (for Settings UI)

    @Published private(set) var isProbing: Bool = false
    @Published private(set) var lastDetected: Bool = false
    @Published private(set) var lastHost: String? = nil
    @Published private(set) var lastLatencyMs: Int? = nil
    @Published private(set) var lastTimestamp: Date? = nil

    // MARK: Persistence keys (also read externally by
    // `ServerConnection.isOnLANNetwork` for the `detected` bool)

    private static let detectedKey = "tvosLANDetected"

    /// The persisted last-probe verdict, readable without touching the
    /// singleton. The CarPlay scene delegate compares this before/after its
    /// own probe to decide whether channel URLs must be rebuilt.
    static var persistedLANDetected: Bool {
        UserDefaults.standard.bool(forKey: detectedKey)
    }
    private static let timestampKey = "tvosLastProbeTimestamp"
    private static let hostKey = "tvosLastProbeHost"
    private static let latencyKey = "tvosLastProbeLatencyMS"

    // MARK: Internal state

    /// Snapshot of URL candidates from the most recent `probe(servers:)`
    /// call. Reused by `reprobe()` on scenePhase foreground + NWPath
    /// `.satisfied` transitions so we don't need to re-plumb the
    /// SwiftData @Query all the way down from RootView.
    private var candidateURLs: [URL] = []

    /// Cancels the in-flight probe when a newer call arrives, so two
    /// overlapping probes (e.g., scenePhase .active landing at the
    /// same moment NWPath fires) don't race each other to
    /// UserDefaults.
    private var currentProbeTask: Task<Void, Never>? = nil

    private let pathMonitor = NWPathMonitor()
    /// Debounce timer for NWPath updates, network-change storms
    /// (Ethernet renegotiation, Wi-Fi roam) emit several .satisfied
    /// transitions in quick succession; we only want to probe once
    /// per storm.
    private var pathDebounce: Task<Void, Never>? = nil

    private init() {
        // Hydrate from UserDefaults so the Settings UI can render the
        // last-known state immediately on cold launch, before the
        // first probe even fires. A probe landing after this will
        // overwrite with fresh values via `record(...)`.
        let defaults = UserDefaults.standard
        self.lastDetected = defaults.bool(forKey: Self.detectedKey)
        let host = defaults.string(forKey: Self.hostKey)
        self.lastHost = (host?.isEmpty == false) ? host : nil
        let latency = defaults.integer(forKey: Self.latencyKey)
        self.lastLatencyMs = latency > 0 ? latency : nil
        let ts = defaults.double(forKey: Self.timestampKey)
        self.lastTimestamp = ts > 0 ? Date(timeIntervalSince1970: ts) : nil

        startPathMonitor()
    }

    // MARK: Public entry points

    /// Primary entry, called from RootView.onAppear, RootView
    /// `onChange(servers.count)`, and the Settings "Refresh LAN
    /// Detection" button. Extracts candidate `localURL` values from
    /// the passed servers, remembers them for future `reprobe()`
    /// calls, and kicks off the probe.
    func probe(servers: [ServerConnection]) {
        // ACTIVE SERVER ONLY (Logan 2026-09-16: inactive server
        // 192.168.50.163 polled every 2 minutes). The probe fired one
        // request per saved server's localURL on launch, on every
        // foreground return and on every network transition, so an
        // inactive playlist's LAN address was polled repeatedly. Only the
        // active playlist's base URL is ever routed, so only its localURL
        // can decide the LAN verdict.
        let probeTargets: [ServerConnection]
        if let active = servers.first(where: { $0.isActive }) {
            probeTargets = [active]
        } else if let first = servers.first, servers.allSatisfy({ !$0.isActive }) {
            probeTargets = [first]
        } else {
            probeTargets = []
        }
        let serversWithoutLocal = probeTargets.filter { $0.localURL.isEmpty }.count
        let candidates = probeTargets.compactMap { s -> URL? in
            guard !s.localURL.isEmpty else { return nil }
            var url = s.localURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if url.hasSuffix("/") { url = String(url.dropLast()) }
            if !url.hasPrefix("http://") && !url.hasPrefix("https://") { url = "http://" + url }
            return URL(string: url)
        }
        self.candidateURLs = candidates

        guard !candidates.isEmpty else {
            // No `localURL` on any server, this is a CONFIG issue,
            // not a network issue. Record a failed probe so the
            // Settings UI shows "No local URL configured" instead
            // of a stale pre-config true value.
            record(detected: false, host: nil, latencyMs: nil)
            print("📡 tvOS LAN probe: SKIPPED, no local URL configured on any server (\(serversWithoutLocal) server(s) missing `localURL`). Set Settings → Server → Local URL to enable LAN routing.")
            return
        }
        print("📡 tvOS LAN probe: starting, \(candidates.count) candidate local URL(s), \(serversWithoutLocal) server(s) without local URL")
        startProbeTask(candidates: candidates)
    }

    /// Re-probe with the most recently remembered candidate set. Used
    /// by scenePhase `.active` and `NWPathMonitor`'s `.satisfied`
    /// transition, neither has a fresh servers array handy, so we
    /// reuse the snapshot from the last `probe(servers:)` call.
    func reprobe() {
        let candidates = self.candidateURLs
        guard !candidates.isEmpty else {
            // First probe hasn't happened yet (rare, would mean
            // scenePhase .active fired before RootView.onAppear).
            // Skip silently; the imminent onAppear probe will hydrate
            // our candidate snapshot.
            return
        }
        print("📡 tvOS LAN probe: re-probing (\(candidates.count) candidate(s))")
        startProbeTask(candidates: candidates)
    }

    /// Awaitable re-probe for the guide/playback failover paths. Runs the
    /// same candidate set + retry/timeout logic as `reprobe()` but returns
    /// only after the verdict is written, so the caller can read the fresh
    /// `effectiveBaseURL` immediately. Returns the new LAN-detected value.
    @discardableResult
    func reprobeAndWait() async -> Bool {
        let candidates = self.candidateURLs
        guard !candidates.isEmpty else { return UserDefaults.standard.bool(forKey: Self.detectedKey) }
        currentProbeTask?.cancel()
        let task = Task { await runProbe(candidates: candidates) }
        currentProbeTask = task
        await task.value
        return UserDefaults.standard.bool(forKey: Self.detectedKey)
    }

    // MARK: Probe core

    private func startProbeTask(candidates: [URL]) {
        // Assume we are NOT on the LAN until this probe positively confirms
        // it. Clearing the persisted detection flag up front means
        // `effectiveBaseURL` defaults to the always-reachable external URL the
        // instant a probe starts (launch, foreground, or network change),
        // rather than routing streams to a possibly-now-unreachable LAN host
        // for the multi-second life of a failing probe. The break this fixes:
        // leaving home Wi-Fi for cellular (getting in the car) left the stale
        // `true` in place, so playback hit the dead LAN URL until a manual
        // Test Connection forced a reprobe. At home the probe re-confirms the
        // LAN in well under a second, and the SSID fast-path keeps routing
        // correct in the meantime whenever the SSID is known.
        if UserDefaults.standard.bool(forKey: Self.detectedKey) {
            UserDefaults.standard.set(false, forKey: Self.detectedKey)
            UserDefaults.standard.set([String](), forKey: Self.reachableURLsKey)
            lastDetected = false
        }
        // Cancel any probe that's still running. The newer call's
        // result should win, a user tapping "Refresh" during a
        // slow in-flight probe shouldn't wait for the old one to
        // time out before their explicit request takes effect.
        currentProbeTask?.cancel()
        currentProbeTask = Task {
            await runProbe(candidates: candidates)
        }
    }

    private func runProbe(candidates: [URL]) async {
        isProbing = true
        defer { isProbing = false }

        // Fast path: if the device is not on WiFi or wired Ethernet, every LAN
        // URL (a private-subnet address) is unreachable by definition. Skip the
        // HEAD probes (which would otherwise eat their full timeout against a
        // dead host) and record the external URL immediately, so a playing
        // stream re-tunes to WAN the instant WiFi drops instead of after a
        // multi-second probe. tvOS is always WiFi/wired, so this only ever
        // trips on iPhone/iPad cellular.
        let currentPath = pathMonitor.currentPath
        if currentPath.status == .satisfied,
           !currentPath.usesInterfaceType(.wifi),
           !currentPath.usesInterfaceType(.wiredEthernet) {
            record(detected: false, host: nil, latencyMs: nil)
            print("📡 LAN probe: off-LAN interface (cellular), external URL, no probe")
            return
        }

        let maxAttempts = 2
        let retryDelayNs: UInt64 = 300_000_000 // 300ms
        var allLogs: [String] = []

        // PER-CANDIDATE verdicts (Logan's 2026-08-13 VPS migration bug):
        // the old early-return-on-first-success made ONE reachable local
        // URL vouch for EVERY server. With two Dispatcharr playlists on
        // the same LAN host, moving one container off-LAN left its
        // localURL dead while the sibling's kept the global flag true -
        // effectiveBaseURL then hammered the dead LAN address in a
        // constant refused-connection retry loop and never fell back to
        // the WAN URL. Every candidate is now probed to completion and
        // the reachable set is persisted; ServerConnection.isOnLANNetwork
        // consults its OWN localURL's verdict.
        var reachable: Set<String> = []
        var firstHost: String? = nil
        var firstLatency: Int? = nil

        for attempt in 1...maxAttempts {
            for baseURL in candidates {
                guard !Task.isCancelled else { return }
                let key = Self.reachabilityKey(for: baseURL)
                if reachable.contains(key) { continue }
                // A held playlist's address (a held Child): no request of any
                // kind; its last verdict stands.
                if DispatcharrRequestGate.shared.isHeldServer(baseURL) {
                    if (UserDefaults.standard.stringArray(forKey: Self.reachableURLsKey) ?? []).contains(key) { reachable.insert(key) }
                    continue
                }
                // A deleted playlist's address: no request (PlaylistRevocation).
                if PlaylistRevocation.shared.isRevoked(url: baseURL.absoluteString, apiKey: nil) { continue }
                // Per-candidate HEAD request with a 2s timeout. Some
                // home routers (notably Ubiquiti) respond slowly to the
                // first connection to a host the ARP table doesn't know
                // yet, so attempt 1 may eat the full timeout warming the
                // path while the 2nd attempt 300ms later then connects
                // fast. 2s x 2 attempts keeps a reachable-but-cold LAN
                // within ~4s worst case while making the leaving-home
                // LAN to WAN failover far snappier than the old 3s x 3
                // (which took ~10s before falling back).
                var request = URLRequest(url: baseURL, timeoutInterval: 2.0)
                request.httpMethod = "HEAD"
                let start = Date()
                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    if let http = response as? HTTPURLResponse, http.statusCode < 500 {
                        // SUCCESS, any 2xx/3xx/4xx response proves
                        // the TCP+HTTP path is alive. 5xx could be
                        // a hung upstream so we don't treat that as
                        // proof of LAN reachability.
                        let host = baseURL.host ?? baseURL.absoluteString
                        allLogs.append("\(host)=\(http.statusCode)/\(ms)ms ✓ (attempt \(attempt)/\(maxAttempts))")
                        reachable.insert(key)
                        if firstHost == nil { firstHost = host; firstLatency = ms }
                    } else if let http = response as? HTTPURLResponse {
                        allLogs.append("\(baseURL.host ?? "?")=\(http.statusCode)/\(ms)ms ✗ (attempt \(attempt))")
                    }
                } catch {
                    let nsErr = error as NSError
                    allLogs.append("\(baseURL.host ?? "?")=err(\(nsErr.code)) (attempt \(attempt))")
                }
            }
            // Stop early once every candidate has answered; otherwise give
            // the stragglers their second attempt.
            if reachable.count == candidates.count { break }
            if attempt < maxAttempts {
                try? await Task.sleep(nanoseconds: retryDelayNs)
                guard !Task.isCancelled else { return }
            }
        }

        record(detected: !reachable.isEmpty, host: firstHost, latencyMs: firstLatency, reachableURLs: reachable)
        if reachable.isEmpty {
            print("📡 tvOS LAN probe: FAILED after \(maxAttempts) attempts, [\(allLogs.joined(separator: ", "))]. Streams will use external URL.")
        } else {
            print("📡 tvOS LAN probe: DETECTED \(reachable.count)/\(candidates.count) local URL(s), [\(allLogs.joined(separator: ", "))]")
        }
    }

    /// Canonical form for matching a probed candidate against a server's
    /// `normalizedLocalURL`: normalized absolute string, lowercased. Both
    /// sides run through the same trim / trailing-slash / scheme-default
    /// normalization before URL construction, so string equality is exact.
    static func reachabilityKey(for url: URL) -> String {
        url.absoluteString.lowercased()
    }

    /// UserDefaults key holding the per-candidate reachable set (array of
    /// reachabilityKey strings). Read by `ServerConnection.isOnLANNetwork`.
    static let reachableURLsKey = "tvosLANReachableURLs"

    /// Commits a probe result to both UserDefaults (so the rest of
    /// the app + cold-launch state can read it synchronously) and
    /// `@Published` state (so the Settings UI can re-render).
    private func record(detected: Bool, host: String?, latencyMs: Int?, reachableURLs: Set<String> = []) {
        let timestamp = Date()
        let defaults = UserDefaults.standard
        defaults.set(detected, forKey: Self.detectedKey)
        // Per-server verdicts. Written on EVERY record so a probe that
        // finds nothing (or the cellular fast path) clears stale entries.
        defaults.set(Array(reachableURLs).sorted(), forKey: Self.reachableURLsKey)
        defaults.set(timestamp.timeIntervalSince1970, forKey: Self.timestampKey)
        defaults.set(host ?? "", forKey: Self.hostKey)
        defaults.set(latencyMs ?? 0, forKey: Self.latencyKey)

        self.lastDetected = detected
        self.lastHost = host
        self.lastLatencyMs = latencyMs
        self.lastTimestamp = timestamp

        // The verdict may have just flipped LAN<->WAN (e.g. the user left
        // home WiFi for cellular). If a live stream is playing, re-point it to
        // the now-correct URL right away rather than waiting for it to freeze
        // and error out on a dead host. `retuneCurrentToActiveURL` is a no-op
        // when nothing is playing or the URL is unchanged, so a no-flip probe
        // costs nothing here.
        if NowPlayingManager.shared.playingItem != nil {
            PlayerSession.shared.retuneCurrentToActiveURL()
        }
    }

    // MARK: NWPathMonitor

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Re-probe on every usable-route update (`.satisfied`),
            // which fires on WiFi/cellular switches and other network
            // changes, not just a cold "just came online", that is how
            // leaving home WiFi triggers the LAN to WAN re-tune. Skip
            // offline / partial-connectivity states (nothing to reach).
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                self.pathDebounce?.cancel()
                self.pathDebounce = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard !Task.isCancelled else { return }
                    self.reprobe()
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }
}

// MARK: - App Entry View (Splash → Root)
// RootView lays out from the first frame, under the splash, so the guide can
// draw while the logo is up; LaunchSplash (SplashView.swift) ends the splash
// as soon as there is something to look at, or after 2.8 s at most. Its
// release is process-wide: backgrounding and foregrounding, or a second
// scene, never replays it.
struct AppEntryView: View {
    #if DEBUG
    /// `-AerioFadeProbeURL <url>`: see the body comment.
    static var fadeProbeURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-AerioFadeProbeURL"),
              args.indices.contains(i + 1) else { return nil }
        return URL(string: args[i + 1])
    }
    #endif
    @ObservedObject private var splash = LaunchSplash.shared
    @Environment(\.modelContext) private var modelContext
    // Observes appearance mode so `.preferredColorScheme` re-resolves live
    // when the user flips Dark / Light / System (or an iCloud sync applies it).
    @ObservedObject private var theme = ThemeManager.shared

    var body: some View {
        ZStack {
            #if DEBUG
            if let probeURL = Self.fadeProbeURL {
                // Test-only harness: boots straight into the native
                // AVPlayer screen with the URL from the launch
                // arguments, bypassing onboarding/server state, so a
                // simulator run can exercise the chrome fade with zero
                // configuration. DEBUG builds only; the URL arrives
                // via launch args, so nothing is bundled.
                NativeHLSPlayerScreen(
                    item: ChannelDisplayItem(
                        id: "fade-probe",
                        name: "Fade Probe",
                        number: "0",
                        logoURL: nil,
                        group: "",
                        categoryOrder: 0,
                        streamURL: probeURL,
                        streamURLs: [probeURL]
                    ),
                    userAgent: nil,
                    overrideURL: probeURL
                )
            } else {
                RootView()
                launchCover
            }
            #else
            RootView()
            launchCover
            #endif
        }
        .animation(.easeOut(duration: LaunchSplash.fade), value: splash.released)
        // Resolved appearance mode: .dark / .light, or nil for System (follow OS).
        // Player chrome and video scrims stay dark independently via their own
        // `.environment(\.colorScheme, .dark)` overrides.
        .preferredColorScheme(theme.resolvedColorScheme)
        .onAppear {
            #if DEBUG
            if Self.fadeProbeURL != nil {
                LaunchSplash.release("debug fade probe")
                return
            }
            #endif
            LaunchSplash.shared.start()
            kickoffSplashTimePreload()
        }
    }

    /// The same splash inside the app's window, under LaunchSplash's own
    /// window: it covers the first frames before that window is up, and the
    /// whole launch if no scene could take one.
    @ViewBuilder
    private var launchCover: some View {
        if !splash.released {
            SplashView()
                .transition(.opacity)
                .zIndex(1)
        }
    }

    /// v1.6.13.x: Pre-warm the channel + EPG cache load DURING the
    /// splash animation, instead of waiting until MainTabView's
    /// `.task(channelServerKey)` fires (which doesn't run until the
    /// 2.8s splash dismisses + RootView mounts + MainTabView lays
    /// out). With "Skip Loading Screen" enabled, the user sees an
    /// empty Live TV tab for that whole window unless we overlap
    /// the network fetch with the splash.
    ///
    /// `ChannelStore.refresh` is now idempotent (see HomeView.swift
    /// the guard short-circuits when a load is already in flight
    /// for the same server), so MainTabView's later call is a no-op
    /// and the channel fetch we kicked off here gets to keep running
    /// without being cancelled + re-issued.
    @MainActor
    private func kickoffSplashTimePreload() {
        let descriptor = FetchDescriptor<ServerConnection>()
        guard let servers = try? modelContext.fetch(descriptor),
              !servers.isEmpty else { return }
        ChannelStore.shared.refresh(servers: servers)

        // Also kick off the SwiftData EPG cache load so the guide
        // can render immediately on first paint with cached programs.
        // `loadFromCache` is `inFlightLoadTask`-coalesced inside
        // GuideStore so MainTabView's later call won't duplicate.
        // GuideStore.loadFromCache logs its own completion line.
        let activeServer = servers.first(where: { $0.isActive }) ?? servers.first
        let activeServerID = activeServer?.id.uuidString ?? "unknown"
        let context = modelContext
        Task {
            _ = await GuideStore.shared.loadFromCache(
                modelContext: context,
                channels: [],
                serverID: activeServerID
            )
        }
    }
}

// MARK: - Root View (Handles Onboarding)
struct RootView: View {
    @Query private var servers: [ServerConnection]
    @Query private var playlists: [M3UPlaylist]
    @Environment(\.modelContext) private var modelContext
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage("hasCompletedInitialEPG") private var hasCompletedInitialEPG = false
    // Observes appearance mode so the app re-resolves its color scheme live
    // when the user changes Dark / Light / System in Settings.
    @ObservedObject private var theme = ThemeManager.shared

    /// Guards against the re-entrant loop: merge → save → servers.count onChange → push → bounce → merge.
    @State private var isMergingRemote = false

    /// Controls the onboarding full-screen cover.
    /// Using fullScreenCover instead of a Group { if/else } view swap avoids
    /// destroying the UITabBarController/UINavigationController hierarchy,
    /// which previously left the UIKit responder chain and tvOS focus engine
    /// in a dead state after iCloud sync.
    @State private var showOnboarding = false
    /// Onboarding rose in this launch (it already asked about Dispatcharr Sync).
    @State private var onboardingShownThisLaunch = false

    /// v1.6.12: drives the post-update "What's new" sheet. Set to
    /// `true` from `onAppear` only when `WhatsNewStore.shouldShow()`
    /// returns true, i.e. user is on a release we have curated
    /// notes for, hasn't already acknowledged this version, and
    /// hasn't permanently opted out. Kept on a slight delay so the
    /// sheet rises after the splash → root transition settles.
    @State private var showWhatsNew = false

    private var hasAnySource: Bool {
        !servers.isEmpty || !playlists.isEmpty
    }

    var body: some View {
        MainTabView()
            // Profiles: switch scrim, launch PIN gate, Apple TV launch picker.
            .modifier(ProfileRootChrome())
            .preferredColorScheme(theme.resolvedColorScheme)
            .fullScreenCover(isPresented: $showOnboarding) {
                NavigationStack {
                    WelcomeView(hasCompletedOnboarding: $hasCompletedOnboarding)
                }
                .preferredColorScheme(theme.resolvedColorScheme)
            }
            .whatsNewSheet(isPresented: $showWhatsNew)
            // One-time "Keep your devices in sync" offer after onboarding's first restore or pull.
            .modifier(SyncProvidersOfferHost(onboardingVisible: showOnboarding))
            // One-time Dispatcharr Sync offer on the first launch after an update.
            .modifier(DsyncUpgradeOfferHost(onboardingVisible: showOnboarding,
                                            onboardingRanThisLaunch: onboardingShownThisLaunch,
                                            blocked: showWhatsNew))
            .onChange(of: showOnboarding) { _, on in if on { onboardingShownThisLaunch = true } }
            // The Dispatcharr record vanished after this device's first read: the owner decides.
            .modifier(DsyncRecordMissingHost(onboardingVisible: showOnboarding))
            // "Sign-in not accepted": the server refused a playlist's API key (once per rejection).
            .modifier(DispatcharrKeyRejectedPromptHost())
            .onAppear {
                debugLog("🟣 RootView.onAppear: hasCompletedOnboarding=\(hasCompletedOnboarding), hasAnySource=\(hasAnySource), servers=\(servers.count)")
                // Launch with playlists but none active: the first in the list.
                if ActivePlaylistHeal.ensure(Array(servers), modelContext: modelContext, reason: "launch") != nil {
                    SyncManager.shared.pushServers(servers.filter { !$0.isGone })
                }

                // Kick off libmpv one-time process-wide init on a
                // background queue. The 2 s `mpv_initialize` cost
                // that used to hit the user on their first channel
                // tap happens here instead, while the splash /
                // channel list is already loading. By the time the
                // user picks a channel, libmpv is warm and
                // `setupMPV` falls into the cheap ~15 ms fast path.
                // Idempotent; safe to call on every render pass.
                // Guarded by `canImport(Libmpv)` because the whole
                // MPV subsystem (and this enum's declaration) lives
                // inside that conditional in MPVPlayerView.swift.
                #if canImport(Libmpv)
                MPVLibraryWarmup.warmUp()
                #endif

                // DEBUG-only: log every Siri Remote button press / dpad
                // movement with a `[REMOTE]` prefix so the devicectl
                // --console log capture can stream remote-input events
                // alongside app lifecycle + MPV timing. No-op on iOS
                // and in release builds.
                RemoteInputLogger.install()

                // Rejected-key gate (DispatcharrKeyBroker, 2026-11-09): the
                // playlist lookup for a refused key, the prompt bridge, and
                // the reload when a held key proves good again.
                DispatcharrKeyPromptModel.shared.install()
                DispatcharrKeyRecheck.shared.onRecovered = { [modelContext] id in
                    let all = (try? modelContext.fetch(FetchDescriptor<ServerConnection>())) ?? []
                    guard let active = all.first(where: { $0.isActive && !$0.isGone }),
                          active.id.uuidString == id else { return }
                    debugLog("[AUTH] held key recovered for \(id.prefix(8)); refreshing the playlist and On Demand")
                    Task { @MainActor in
                        await ChannelStore.shared.forceRefresh(servers: all, modelContext: modelContext,
                                                               userInitiated: false)
                        VODStore.shared.refreshMovies(servers: all)
                        VODStore.shared.refreshSeries(servers: all)
                    }
                }

                // Share model context with WatchProgressManager for VOD resume tracking
                WatchProgressManager.modelContext = modelContext
                WatchlistManager.modelContext = modelContext
                // Dispatcharr Sync: idle unless Settings > Sync turns it on.
                DispatcharrSyncManager.shared.start()
                // Rule 4 coordinator: registers the Rule 5 "choice pending" gate with the manager.
                _ = SetupSourceCoordinator.shared
                // iCloud side of Dispatcharr Sync coexistence: backup format and the launch retry.
                CloudSnapshotSync.shared.start()
                if !hasCompletedOnboarding && !hasAnySource {
                    showOnboarding = true
                }

                // v1.6.12: post-update "What's new" pop-up. Only fire
                // when the onboarding cover isn't being raised (we
                // don't want two modals stacking on the very first
                // launch) and the store says we have a fresh release
                // entry the user hasn't seen yet.
                //
                // `isExistingUser` resolves the v1.6.11 → v1.6.12
                // upgrade case: the marker UserDefault didn't exist
                // pre-1.6.12, so on the first launch with this code
                // an upgrader's `lastSeenVersion` is nil. Without
                // this signal the store would mistake them for a
                // fresh install and silently skip. Anyone with
                // servers configured or onboarding marked complete
                // is conclusively an existing user.
                //
                // The 0.6 s delay lets the splash → MainTabView
                // opacity transition finish so the sheet animates in
                // cleanly instead of racing the splash fade.
                let isExistingUser = hasCompletedOnboarding || hasAnySource
                // A launch driven by -settingsPage / AERIO_SETTINGS_PAGE or
                // by a parked aerio://settings link is a screenshot run: the
                // sheet would sit over the page being captured. Short-circuit
                // BEFORE `shouldShow`, which writes the fresh-install marker
                // as a side effect, so the notes are neither shown nor
                // consumed and the user still sees them next launch.
                if !showOnboarding
                    && !SettingsDeepLink.shared.isAutomatedLaunch
                    && WhatsNewStore.shouldShow(isExistingUser: isExistingUser) {
                    Task { @MainActor in
                        // RootView now lays out under the launch splash: the
                        // 0.6 s counts from the splash's release, not mount.
                        while !LaunchSplash.shared.released { try? await Task.sleep(nanoseconds: 100_000_000) }
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        // What's New waits for the launch PIN gate (security fix 2026-11-12).
                        while ProfileManager.shared.launchLocked { try? await Task.sleep(nanoseconds: 500_000_000) }
                        // Re-check after the delay: if the user
                        // backgrounded the app or onboarding raced in
                        // during the wait, skip silently.
                        if !showOnboarding && !showWhatsNew {
                            showWhatsNew = true
                        }
                    }
                }

                // The one-time "New: Live Rewind" prompt was retired 2026-10-27.
                // One-time cleanup: purge EPGProgram rows belonging to any
                // server that no longer exists. Fixes historical damage
                // from an earlier build where server deletion didn't
                // cascade EPG rows, users who deleted a server type and
                // re-added the same server via a different type would end
                // up with orphaned EPG data that left the guide empty.
                pruneOrphanedEPGPrograms()
                // v1.6.8 (Codex D1): one-shot KVS → iCloud Keychain
                // credential migration. For every server, copy any
                // local-Keychain credential into the iCloud-synchronizable
                // Keychain so a user's existing v1.6.7 install rolls
                // forward without re-auth and so brand-new devices
                // signed into the same Apple ID get credentials via
                // Keychain (E2E encrypted) instead of relying on KVS
                // plaintext. Idempotent: `migrateToSynchronizable`
                // skips keys already in iCloud Keychain. The
                // `kvsToKeychainMigrationDoneV1` flag prevents the
                // (cheap) walk on every launch, the migration only
                // needs to run once per device, since
                // `mergeRemoteServers` and `saveCredentialsSynced`
                // both write to iCloud Keychain on every save going
                // forward.
                //
                // Default Live TV View is now a PER-DEVICE preference. It used
                // to ride the synced key set, so an iPhone's "list" could
                // clobber the Apple TV's Guide default (the guide silently
                // opened in List after a sync). Clear the possibly-clobbered
                // value once so each device falls back to its form-factor
                // default going forward.
                clearLegacySyncedDefaultViewIfNeeded()
                migrateCredentialsToICloudKeychainIfNeeded()
                // v1.6.23: re-publish servers to iCloud KVS so the
                // payload includes credentials again. v1.6.12 stopped
                // emitting `_password` / `_apiKey` to KVS on the theory
                // that iCloud Keychain (kSecAttrSynchronizable) would
                // carry credentials cross-device. That assumption broke
                // for users who hadn't enabled iCloud Keychain on their
                // Apple TV / second device, the server config synced,
                // but every API call returned 401 (Freyguy1975 v1.6.22
                // report). v1.6.23's `serialize` re-includes the
                // credentials; this republish forces an immediate
                // overwrite of the legacy credential-stripped payload
                // sitting in KVS so existing multi-device users
                // immediately benefit.
                //
                // Function name kept for diff continuity but it now
                // republishes-with-credentials rather than purging-
                // credentials. The previous purge ran on a different
                // flag so this republish fires for both already-purged
                // installs and for upgrade installs that never ran the
                // v1.6.12 purge.
                republishServersWithCredentialsIfNeeded()
                // v1.6.20: silently auto-detect the Dispatcharr
                // auth header shape for any verified server still
                // missing one. Closes the v1.6.19→v1.6.20 upgrade
                // window where the back-compat `.both` fallback
                // could briefly resurface the v1.6.16 VOD-episodes-
                // empty bug until the user manually re-ran Test
                // Connection. No-op once every server has a
                // persisted shape (either from this discovery or
                // from iCloud sync).
                discoverDispatcharrAuthModeIfNeeded()
                // Cross-platform LAN probe (formerly tvOS-only). On
                // iOS this complements the SSID-based detection so
                // hardwired iPads / Mac Catalyst still get LAN
                // routing even when SSID resolution returns nil.
                TVLANProbe.shared.probe(servers: servers)
                #if os(tvOS)
                // If the user has no server configured (fresh install,
                // uninstall+reinstall, or manually cleared), wipe any
                // stale Top Shelf data from a previous install. Keychain
                // items survive app deletion on iOS/tvOS, so without this
                // the Top Shelf keeps showing old channels/Continue
                // Watching until the user reconfigures a server.
                if !hasAnySource {
                    TopShelfDataManager.clearAll()
                }
                // Initial Top Shelf sync for Continue Watching
                if let all = try? modelContext.fetch(FetchDescriptor<WatchProgress>()) {
                    let srv = (try? modelContext.fetch(FetchDescriptor<ServerConnection>())) ?? []
                    TopShelfDataManager.syncContinueWatching(all, servers: srv)
                }
                #endif
            }
            .onChange(of: hasCompletedOnboarding) { _, done in
                if done && showOnboarding {
                    showOnboarding = false
                }
            }
            .onChange(of: hasAnySource) { _, has in
                // The Welcome sync chain (restore, backup update, Dispatcharr
                // Sync step) keeps onboarding up after the playlist lands and
                // finishes it itself through hasCompletedOnboarding.
                if has && showOnboarding && OnboardingHold.shared.holding {
                    debugLog("[SYNC] onboarding kept up: chain in progress")
                    return
                }
                if has && showOnboarding {
                    showOnboarding = false
                    if !hasCompletedOnboarding {
                        hasCompletedOnboarding = true
                    }
                }
            }
            .onChange(of: servers.count) { _, count in
                debugLog("🟡 RootView.onChange(servers.count): count=\(count), isMergingRemote=\(isMergingRemote)")
                // Re-probe LAN whenever servers change (e.g., iCloud
                // sync delivers a server with localURL). Cross-
                // platform as of v1.6.8, see TVLANProbe header.
                TVLANProbe.shared.probe(servers: servers)
                guard !isMergingRemote else {
                    debugLog("🟡 RootView.onChange(servers.count): SKIPPED (isMergingRemote)")
                    return
                }
                SyncManager.shared.pushServers(servers)
            }
            // Listen for remote server changes from iCloud
            .onReceive(NotificationCenter.default.publisher(for: .syncManagerDidReceiveRemoteServers)) { notification in
                guard let remoteServers = notification.userInfo?["servers"] as? [SyncedServer] else { return }
                let isInitial = notification.userInfo?["isInitial"] as? Bool ?? false
                let replace = notification.userInfo?["replace"] as? Bool ?? false
                debugLog("🟢 RootView: received \(remoteServers.count) servers, isInitial=\(isInitial), replace=\(replace)")
                isMergingRemote = true
                mergeRemoteServers(remoteServers, isInitial: isInitial, replace: replace)
                debugLog("🟢 RootView: merge done. servers=\(servers.count)")

                if isInitial && !remoteServers.isEmpty {
                    UserDefaults.standard.set(true, forKey: "launchOnLiveTV")
                }

                // Release merge guard on next run-loop iteration so any remaining
                // SwiftUI @Query side-effects from the save() are fully processed.
                DispatchQueue.main.async {
                    debugLog("🟢 RootView: releasing isMergingRemote")
                    isMergingRemote = false
                    // v1.6.20: a sync delivery may have brought in
                    // a verified server from another device that
                    // never ran auth-mode discovery (e.g., that
                    // device was on v1.6.19 when the server was
                    // added). Run discovery again now that we
                    // have the merged set in the local store.
                    discoverDispatcharrAuthModeIfNeeded()
                }
            }
            // SyncManager asks the app to push current servers (first-device scenario)
            .onReceive(NotificationCenter.default.publisher(for: .syncManagerNeedsPush)) { notification in
                let immediate = notification.userInfo?["immediate"] as? Bool ?? false
                SyncManager.shared.pushServers(servers, immediate: immediate)
                // Also push watch progress on initial sync
                if let ctx = WatchProgressManager.modelContext,
                   let all = try? ctx.fetch(FetchDescriptor<WatchProgress>()) {
                    SyncManager.shared.pushWatchProgress(all, immediate: immediate)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .watchProgressDidChange)) { _ in
                guard !isMergingRemote else { return }
                if let ctx = WatchProgressManager.modelContext,
                   let all = try? ctx.fetch(FetchDescriptor<WatchProgress>()) {
                    SyncManager.shared.pushWatchProgress(all)
                    #if os(tvOS)
                    let srv = (try? ctx.fetch(FetchDescriptor<ServerConnection>())) ?? []
                    TopShelfDataManager.syncContinueWatching(all, servers: srv)
                    #endif
                }
            }
    }

    // MARK: - Orphaned EPG Cleanup

    /// One-time cleanup that deletes any `EPGProgram` rows whose `serverID`
    /// doesn't match an existing `ServerConnection`. Runs on every launch
    /// but is effectively a no-op after the first successful run unless
    /// the user's SwiftData is corrupted again.
    ///
    /// Why this exists: in builds prior to v1.3.4, deleting a
    /// `ServerConnection` from Settings did not cascade-delete the
    /// `EPGProgram` rows associated with that server. Users who (for
    /// example) deleted their Xtream Codes playlist and added the same
    /// server back via Dispatcharr API would see an empty Live TV guide
    /// because `loadFromCache` would find the orphaned XC rows, compute
    /// them as "fresh" (they were recent), skip the network fetch, and
    /// try to render a guide keyed by XC channel IDs that don't match
    /// the new Dispatcharr channel IDs.
    ///
    /// v1.3.4 fixes the root cause by cascade-deleting on server removal,
    /// AND scoping `loadFromCache` to the active server so orphaned rows
    /// can't leak in. This function handles users who are UPGRADING from
    /// a buggy build and still have orphans sitting in their storage.
    /// v1.6.8 (Codex D1): one-shot launch migration that walks every
    /// `ServerConnection` and copies its local-Keychain credentials
    /// into the iCloud-synchronizable Keychain via
    /// `KeychainHelper.migrateToSynchronizable`. Gated by a UserDefaults
    /// flag so the (cheap) walk runs at most once per device.
    ///
    /// Why it's safe to run unconditionally idempotent:
    ///   • `migrateToSynchronizable` reads the local Keychain item
    ///     and skips writing to iCloud Keychain when an iCloud item
    ///     already exists for the same key. So re-running can't
    ///     corrupt or downgrade an already-migrated credential.
    ///   • Local Keychain items remain in place, we don't delete
    ///     them. `effectivePassword`/`effectiveApiKey` prefer the
    ///     iCloud copy while credential sync is enabled, but fall
    ///     back to the local copy when sync is off.
    ///
    /// History: v1.6.12 stopped writing `_password` / `_apiKey` to KVS and
    ///   relied on iCloud Keychain (kSecAttrSynchronizable) to carry
    ///   credentials cross-device. That broke for users without iCloud
    ///   Keychain on a second device (commonly Apple TV), so v1.6.23 RESTORED
    ///   the KVS credential carry in `SyncManager.serialize` and added
    ///   `republishServersWithCredentialsIfNeeded` (below) to overwrite the
    ///   credential-stripped payload v1.6.12 left in KVS. This Keychain
    ///   migration still runs so iCloud Keychain stays populated where it IS
    ///   available; the KVS carry is the reliable fallback where it is not.
    ///   (There is no purge task; an earlier revision referenced a
    ///   `purgeKVSPlaintextCredentialsIfNeeded` that no longer exists.)
    /// One-time cleanup: `defaultLiveTVView` used to be in the synced key set,
    /// so a phone's "list" default could overwrite an Apple TV's "guide" (the
    /// guide would silently open in List after a sync). It is now a per-device
    /// @AppStorage value; clear the possibly-clobbered value exactly once so
    /// each device falls back to its form-factor default (Apple TV / iPad ->
    /// Guide, iPhone -> List). The user can re-pick per device and it stays local.
    private func clearLegacySyncedDefaultViewIfNeeded() {
        let flagKey = "defaultLiveTVViewUnsyncedClearedV1"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }
        UserDefaults.standard.removeObject(forKey: "defaultLiveTVView")
        UserDefaults.standard.set(true, forKey: flagKey)
    }

    private func migrateCredentialsToICloudKeychainIfNeeded() {
        let flagKey = CredentialLaunchCopyRule.flagKey
        let done = UserDefaults.standard.bool(forKey: flagKey)
        // Once per device, and only with iCloud Sync AND Credentials on
        // (CredentialLaunchCopyRule): with Credentials off, or after Delete
        // from iCloud > Credentials or Clear iCloud Data (which leave the
        // flag set), nothing is copied. The flag is set either way, so a
        // sign-in reaches iCloud Keychain later only when it is saved with
        // Credentials on (`saveCredentialsSynced`).
        guard CredentialLaunchCopyRule.shouldCopy(done: done,
                                                  syncOn: SyncManager.shared.isSyncEnabled,
                                                  credentialsOn: SyncCategory.credentials.isEnabled) else {
            if !done { UserDefaults.standard.set(true, forKey: flagKey) }
            return
        }
        var migrated = 0
        for server in servers {
            let id = server.id.uuidString
            if KeychainHelper.migrateToSynchronizable(key: "password_\(id)") {
                migrated += 1
            }
            if KeychainHelper.migrateToSynchronizable(key: "apiKey_\(id)") {
                migrated += 1
            }
        }
        UserDefaults.standard.set(true, forKey: flagKey)
        if migrated > 0 {
            DebugLogger.shared.log(
                "Credential migration: copied \(migrated) credential(s) to iCloud Keychain across \(servers.count) server(s)",
                category: "Sync", level: .info)
        }
    }

    /// One-shot launch task that re-publishes servers to iCloud KVS
    /// so the payload includes credentials again on v1.6.23+.
    ///
    /// Background: pre-v1.6.12 clients pushed `_password` / `_apiKey`
    /// in the KVS per-server dict. v1.6.12 stopped emitting those keys
    /// on the theory that iCloud Keychain (kSecAttrSynchronizable)
    /// would carry credentials cross-device. That assumption broke for
    /// users who hadn't enabled iCloud Keychain on a second device
    /// (most common: Apple TV with iCloud Keychain disabled). The
    /// server metadata synced via KVS, the playlist rendered, every
    /// API call returned 401, and there was no UX recovery short of
    /// re-typing the API key on every device. Field reports starting
    /// in v1.6.22 (Freyguy1975, multiple Apple TV deployments) made it
    /// clear the Keychain-only path is unreliable in practice.
    ///
    /// v1.6.23 restored the KVS credential carry in `serialize`. This
    /// task forces an immediate non-debounced push so the legacy
    /// credential-stripped payload that's been sitting in KVS since
    /// v1.6.12 gets overwritten with the v1.6.23 shape. After one
    /// successful run the `kvsCredentialRepublishDoneV1_6_23` flag
    /// prevents re-runs.
    ///
    /// Safe when iCloud Sync is disabled, we early-out, since with
    /// Sync off we never write to KVS. If the user later enables Sync,
    /// the next natural push (fired on the toggle) carries the new
    /// credential-bearing shape.
    private func republishServersWithCredentialsIfNeeded() {
        let flagKey = "kvsCredentialRepublishDoneV1_6_23"
        if UserDefaults.standard.bool(forKey: flagKey) { return }

        guard SyncManager.shared.isSyncEnabled else {
            UserDefaults.standard.set(true, forKey: flagKey)
            return
        }
        guard !servers.isEmpty else {
            UserDefaults.standard.set(true, forKey: flagKey)
            return
        }

        // Force a non-debounced push so the cloud KVS gets the new
        // credential-bearing payload immediately. `pushServers` calls
        // the v1.6.23 `serialize`, which re-emits `_password` /
        // `_apiKey` (gated on `SyncCategory.credentials.isEnabled`).
        SyncManager.shared.pushServers(servers, immediate: true)
        UserDefaults.standard.set(true, forKey: flagKey)
        DebugLogger.shared.log(
            "KVS credential republish: scheduled immediate push for \(servers.count) server(s)",
            category: "Sync", level: .info)
    }

    /// v1.6.20: Silent auto-discovery of the Dispatcharr auth header
    /// shape for any verified server whose `dispatcharrAuthMode` is
    /// still empty. Closes the v1.6.19→v1.6.20 upgrade window where
    /// users who installed v1.6.20 but didn't manually re-tap Test
    /// Connection were left with the back-compat default (`.both`),
    /// which could briefly resurface the v1.6.16 VOD-episodes-empty
    /// bug for some series before the user happened to test
    /// connection again.
    ///
    /// Behavior:
    ///  - Runs on every cold launch, but is a no-op for any server
    ///    whose `dispatcharrAuthMode` is already populated (either
    ///    from a manual Test Connection on this device or via
    ///    iCloud sync from another device that already discovered).
    ///  - Only runs against servers with `isVerified == true` so
    ///    we don't burn HTTP requests against a server the user
    ///    never successfully connected to in the first place.
    ///  - Detached background Task per server, with the result
    ///    written back on the main actor through a fresh fetch (no
    ///    main-thread blocking, no holding the ModelContext across
    ///    suspension points).
    ///  - Silent on failure: a transient network blip or a
    ///    temporarily-unreachable server leaves the field empty,
    ///    and the next launch retries.
    ///
    /// This is intentionally launch-only (not foreground/network-
    /// reachability triggered). Once the flag is populated, it
    /// sticks across launches and across iCloud sync, so a single
    /// successful discovery on any device on the user's Apple ID
    /// permanently fixes the upgrade window for every device.
    private func discoverDispatcharrAuthModeIfNeeded() {
        // ACTIVE SERVER ONLY (Logan 2026-09-16: inactive server
        // 192.168.50.163 polled every 2 minutes). The header-shape probe is
        // a launch-time network call; running it for saved but inactive
        // playlists put a request (and a timeout) on servers this device is
        // not using. The flag is discovered the moment that playlist is made
        // active, which is the only time it matters.
        let needsProbe: (ServerConnection) -> Bool = {
            $0.type == .dispatcharrAPI && $0.isVerified && $0.dispatcharrAuthMode.isEmpty
        }
        let candidates: [ServerConnection]
        if let active = servers.first(where: { $0.isActive }) {
            candidates = needsProbe(active) ? [active] : []
        } else if let first = servers.first, servers.allSatisfy({ !$0.isActive }) {
            candidates = needsProbe(first) ? [first] : []
        } else {
            candidates = []
        }
        guard !candidates.isEmpty else { return }

        DebugLogger.shared.log(
            "Auth-mode auto-discovery: \(candidates.count) Dispatcharr server(s) need a header-shape probe",
            category: "Sync", level: .info)

        // Snapshot per-server inputs on the main actor so the
        // detached Task never touches the SwiftData model.
        struct Probe: Sendable {
            let id: UUID
            let baseURL: String
            let apiKey: String
            let userAgent: String
        }
        let probes: [Probe] = candidates.map {
            Probe(id: $0.id,
                  baseURL: $0.effectiveBaseURL,
                  apiKey: $0.effectiveApiKey,
                  userAgent: $0.effectiveUserAgent)
        }
        let container = modelContext.container

        Task.detached(priority: .utility) {
            for probe in probes {
                // Default `.xapikey` start point. verifyConnection
                // auto-falls-back to `.both` and `.bearer` on HTTP
                // 401 and returns whichever shape worked.
                let api = DispatcharrAPI(baseURL: probe.baseURL,
                                         auth: .apiKey(probe.apiKey),
                                         userAgent: probe.userAgent,
                                         authMode: .xapikey)
                do {
                    let info = try await api.verifyConnection()
                    guard let mode = info.discoveredAuthMode else {
                        debugLog("Auth-mode auto-discovery: \(probe.baseURL) verified but no mode reported (legacy code path)")
                        continue
                    }
                    // Persist on the main actor through a fresh
                    // ModelContext fetch. Capturing the SwiftData
                    // model into the detached Task is unsafe.
                    await MainActor.run {
                        // Fresh main-actor context off the same
                        // shared container. Lets us safely fetch
                        // and write without holding a model
                        // reference across the await suspension.
                        let context = ModelContext(container)
                        let id = probe.id
                        let descriptor = FetchDescriptor<ServerConnection>(
                            predicate: #Predicate<ServerConnection> { $0.id == id }
                        )
                        guard let server = try? context.fetch(descriptor).first else {
                            debugLog("Auth-mode auto-discovery: server \(probe.id) not found at write time (deleted?)")
                            return
                        }
                        // Re-check the empty guard. If the user
                        // tapped Test Connection manually while
                        // we were probing, or another device's
                        // sync landed first, don't overwrite.
                        guard server.dispatcharrAuthMode.isEmpty else {
                            debugLog("Auth-mode auto-discovery: server \(probe.id) already has mode \"\(server.dispatcharrAuthMode)\", skipping write")
                            return
                        }
                        server.dispatcharrAuthMode = mode.rawValue
                        try? context.save()
                        DebugLogger.shared.log(
                            "Auth-mode auto-discovery: \(probe.baseURL) → .\(mode.rawValue) (persisted)",
                            category: "Sync", level: .info)
                        // Push so other devices on the same iCloud
                        // account inherit immediately. Re-fetch the
                        // full set so the push payload includes
                        // every server, not just the one we just
                        // mutated.
                        let allServers = (try? context.fetch(FetchDescriptor<ServerConnection>())) ?? []
                        SyncManager.shared.pushServers(allServers, immediate: true)
                    }
                } catch {
                    DebugLogger.shared.log(
                        "Auth-mode auto-discovery: \(probe.baseURL) failed (\(error.localizedDescription)), will retry next launch",
                        category: "Sync", level: .warning)
                }
            }
        }
    }

    private func pruneOrphanedEPGPrograms() {
        // Fetch + iterate all EPGProgram rows on the main MainActor
        // context WAS the dominant cost of warm-relaunch startup on
        // the torture playlist (97k rows × 2+ seconds of main-thread
        // fetch + loop). We now push both the fetch AND the delete
        // loop to a background `ModelContext` and narrow the fetch
        // via a predicate so SQLite only returns the rows we're
        // actually going to delete, which is almost always zero.
        //
        // Note: the v1.6.7 XMLTV category-fix migration USED to live
        // here too, but moved into `GuideStore.loadFromCache` so the
        // purge + the SwiftData fetch happen on the same background
        // ModelContext in strict order. Running them as two separate
        // detached tasks at different priorities raced, the higher-
        // priority loadFromCache read the old rows before the
        // lower-priority prune could delete them, and those old
        // concatenated-category strings landed in GuideStore.programs
        // and persisted through the session.
        let liveServerIDArray = servers.map { $0.id.uuidString }
        let container = modelContext.container
        Task.detached(priority: .utility) {
            let bgContext = ModelContext(container)
            let descriptor = FetchDescriptor<EPGProgram>(
                predicate: #Predicate<EPGProgram> { !liveServerIDArray.contains($0.serverID) }
            )
            guard let orphans = try? bgContext.fetch(descriptor), !orphans.isEmpty else { return }
            for ep in orphans { bgContext.delete(ep) }
            try? bgContext.save()
            debugLog("🗑️ Pruned \(orphans.count) orphaned EPGProgram rows (background)")
        }
    }

    // MARK: - Merge Remote Servers

    /// Merges servers received from iCloud into local SwiftData.
    /// Conflict resolution: most recent `lastConnected` wins.
    /// On initial import (fresh install, no local servers), `isActive` from the
    /// remote is respected so the previously-active server is ready to use immediately.
    /// - Parameter replace: the user explicitly asked to overwrite this device
    ///   with the cloud copy ("Pull from iCloud", confirmed by a destructive
    ///   dialog). Remote wins every field conflict and the young-server
    ///   race-guard below is bypassed, because "this local server is only 3
    ///   seconds old" is not a reason to keep it when the user just asked for
    ///   the cloud's list verbatim. The empty-remote guard still holds: a
    ///   replace against an EMPTY cloud never wipes the device.
    private func mergeRemoteServers(_ remoteServers: [SyncedServer], isInitial: Bool = false, replace: Bool = false) {
        let localByID = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0) })
        let wasEmpty = servers.isEmpty

        // Collect credentials to save to Keychain asynchronously after the merge,
        // keeping the main-thread work (SwiftData insert) fast.
        var pendingCredentials: [(key: String, value: String)] = []
        /// 2026-09-12 lag hunt: the save below ran even when the merge changed
        /// nothing, and the @Query republish it triggered re-evaluated RootView
        /// and the entire MainTabView tree (measured: 2426 ms and 2363 ms main
        /// thread blocks, one per launch, plus a fresh MainTabView instance).
        var didMutate = false
        // Per playlist (Logan 2026-11-10, stale never beats newer): newest
        // change or deletion wins, a tie keeps iCloud's, a playlist deleted
        // here is not re-added, and absence deletes only once a pull recorded
        // what iCloud had (SyncManager.serverMergePlan). A replace mirrors the cloud.
        let plan = SyncManager.shared.serverMergePlan(remote: remoteServers, local: servers)
        var liveAfter = Set(servers.filter { !$0.isGone }.map { $0.id.uuidString })
        var removedApplied: [String: TimeInterval] = [:]
        var inserted: [ServerConnection] = []

        for remote in remoteServers {
            let pick = plan.picks[remote.id.uuidString]
            if let local = localByID[remote.id] {
                // Existing server: copy the fields when iCloud's record is newer.
                if replace || (pick == .remote && plan.newer.contains(remote.id.uuidString)) {
                    didMutate = true
                    if local.type == .dispatcharrAPI {
                        // Before iCloud's address is written: the other profiles'
                        // stored sign-ins are held (ProfileHostHold, review finding
                        // A-APP-1); the switch to the default profile and the
                        // same-server check follow once this merge has written it.
                        ProfileManager.shared.routeWillChangeNow(local.id.uuidString, oldBase: local.baseURL, oldLocal: local.localURL,
                                                                 newBase: remote.baseURL, newLocal: remote.localURL)
                        // Jobs walking the old address stop; they start again on the
                        // next turn, once this merge has written the new one.
                        if PlaylistRoute.changed(oldBase: local.baseURL, newBase: remote.baseURL,
                                                 oldLocal: local.localURL, newLocal: remote.localURL) {
                            let pid = local.id.uuidString
                            RouteChangeJobs.started(pid)
                            Task { @MainActor in RouteChangeJobs.landed(pid) }
                        }
                    }
                    local.name = remote.name
                    local.baseURL = remote.baseURL
                    local.username = remote.username
                    local.epgURL = remote.epgURL
                    local.sortOrder = remote.sortOrder
                    local.isVerified = remote.isVerified
                    local.localURL = remote.localURL
                    local.localEPGURL = remote.localEPGURL
                    local.homeSSID = remote.homeSSID
                    local.lastConnected = remote.lastConnected
                    // v1.6.20: adopt remote's auto-detected Dispatcharr
                    // auth shape if it discovered one. Empty remote
                    // value (no detection yet on the source device)
                    // doesn't overwrite a working local discovery.
                    if !remote.dispatcharrAuthMode.isEmpty {
                        local.dispatcharrAuthMode = remote.dispatcharrAuthMode
                    }
                    // v1.7: adopt remote's credential type. Empty
                    // remote value (legacy v1.6.x sender) leaves the
                    // local field alone, for an existing API-key
                    // server that's exactly right, since the local
                    // raw is also "" and resolves to .apiKey.
                    if !remote.dispatcharrCredentialTypeRaw.isEmpty {
                        local.dispatcharrCredentialTypeRaw = remote.dispatcharrCredentialTypeRaw
                    }
                    // v1.7.x: adopt the connected user's permission tier
                    // so the server-side Record / DVR affordances gate
                    // consistently across devices. deserialize defaults
                    // an absent value to 10 (admin), so a legacy sender
                    // (no key) or an admin server leaves the local field
                    // at the recording-capable default; only a positively
                    // synced sub-10 value restricts.
                    local.dispatcharrUserLevel = remote.dispatcharrUserLevel
                    // Adopt the WHOLE per-user capability snapshot, not
                    // just the level. Adopting the level alone is what let
                    // a synced playlist arrive with no DVR permission and
                    // resolve to view-only. A remote with no snapshot
                    // (older sender) must never clobber a good local one,
                    // so the adoption is gated on the remote having one.
                    if remote.dispatcharrPermissionsFetchedAt != nil
                        || !remote.dispatcharrCustomPropertiesJSON.isEmpty {
                        local.dispatcharrIsStaff = remote.dispatcharrIsStaff
                        local.dispatcharrIsSuperuser = remote.dispatcharrIsSuperuser
                        local.dispatcharrCustomPropertiesJSON = remote.dispatcharrCustomPropertiesJSON
                        local.dispatcharrPermissionsFetchedAt = remote.dispatcharrPermissionsFetchedAt
                        local.dispatcharrCapabilitiesSchema = remote.dispatcharrCapabilitiesSchema
                        local.dispatcharrSystemCatchupEnabled = remote.dispatcharrSystemCatchupEnabled
                    }
                    // v1.7.x: adopt the connected user's assigned Channel
                    // Profile id(s) so the child-safety channel filter is
                    // consistent across devices. deserialize defaults an
                    // absent value to "" (no profile = show all), so a
                    // legacy sender (no key) or an unrestricted server
                    // leaves the local field unfiltered; only a positively
                    // synced non-empty value applies the filter.
                    local.dispatcharrChannelProfileIDs = remote.dispatcharrChannelProfileIDs
                    // Task #189: adopt the user-chosen Channel Profile so
                    // the synced lineup matches across devices.
                    local.dispatcharrSelectedProfileID = remote.dispatcharrSelectedProfileID
                    // Catch-up: adopt the remote guide-history retention
                    // so the replay window matches across devices.
                    local.epgRetentionDays = remote.epgRetentionDays
                    remote.applyPlaylistSettings(to: local)
                    // Which playlist is selected is normally a per-device
                    // choice and never synced. A replace is the exception:
                    // the user asked this device to mirror the cloud, and
                    // if the locally-active playlist is one the replace is
                    // about to delete, the device would be left with none
                    // selected (every call site falls back to
                    // `servers.first`, so it degrades to an arbitrary pick
                    // rather than an obviously-wrong one).
                    if replace {
                        local.isActive = remote.isActive
                    }
                    SyncManager.shared.noteServerAdopted(local, changedAt: remote.knownChangedAt)
                    DebugLogger.shared.log("SyncManager: updated server \(remote.name) from iCloud",
                                           category: "Sync", level: .info)
                }
                // Credentials sync through iCloud Keychain; an old record's copy
                // only fills a Keychain that has none (SyncManager.credentialsToAdopt).
                pendingCredentials += SyncManager.shared.credentialsToAdopt(remote)
            } else {
                // Deleted here (or by its deletion time elsewhere): not re-added.
                guard replace || pick == .remote else {
                    debugLog("[SYNC] playlist \(remote.id.uuidString.prefix(8)) from iCloud not added: deleted here after its last change")
                    continue
                }
                // New server from another device, insert locally.
                // Respect isActive from remote only on initial import of a fresh install,
                // so the user's previously-active server is ready without manual selection.
                // ... or when the user explicitly asked to mirror the cloud.
                let shouldActivate = ((isInitial && wasEmpty) || replace) && remote.isActive
                let newServer = ServerConnection(
                    name: remote.name,
                    type: remote.type,
                    baseURL: remote.baseURL,
                    username: remote.username,
                    epgURL: remote.epgURL,
                    isActive: shouldActivate,
                    localURL: remote.localURL,
                    localEPGURL: remote.localEPGURL,
                    homeSSID: remote.homeSSID
                )
                // Preserve the original UUID so credentials match across devices
                newServer.id = remote.id
                // Restored here: what a delete in this session revoked for it is lifted.
                PlaylistRevocation.shared.lift(matching: PlaylistLockdown.liftFingerprint(
                    id: remote.id.uuidString, baseURL: remote.baseURL, localURL: remote.localURL,
                    username: remote.username))
                newServer.sortOrder = remote.sortOrder
                newServer.createdAt = remote.createdAt
                newServer.lastConnected = remote.lastConnected
                newServer.isVerified = remote.isVerified
                // v1.6.20: inherit the auto-detected Dispatcharr auth
                // shape from the source device so the new install
                // doesn't have to re-run discovery on first cold
                // start. Empty remote value falls through to the
                // model default of `""` which `dispatcharrHeaderMode`
                // resolves to `.both` for back-compat.
                newServer.dispatcharrAuthMode = remote.dispatcharrAuthMode
                // v1.7: inherit the credential type so a server set
                // up via Direct Connect on the source device also
                // logs in via Direct Connect on this device. Empty
                // remote value falls through to "" which resolves to
                // `.apiKey` (the legacy default).
                newServer.dispatcharrCredentialTypeRaw = remote.dispatcharrCredentialTypeRaw
                // v1.7.x: inherit the connected user's permission tier so
                // the server-side Record / DVR affordances gate the same
                // way on this device. Absent in the payload defaults to
                // 10 (admin = recording-capable) via deserialize.
                newServer.dispatcharrUserLevel = remote.dispatcharrUserLevel
                // Inherit the WHOLE per-user capability snapshot so the
                // new device gates on the same facts. When the sender had
                // none, the fields stay at their defaults and every
                // capability reads `.unknown` (affordances enabled) until
                // this device runs its own probe.
                newServer.dispatcharrIsStaff = remote.dispatcharrIsStaff
                newServer.dispatcharrIsSuperuser = remote.dispatcharrIsSuperuser
                newServer.dispatcharrCustomPropertiesJSON = remote.dispatcharrCustomPropertiesJSON
                newServer.dispatcharrPermissionsFetchedAt = remote.dispatcharrPermissionsFetchedAt
                newServer.dispatcharrCapabilitiesSchema = remote.dispatcharrCapabilitiesSchema
                newServer.dispatcharrSystemCatchupEnabled = remote.dispatcharrSystemCatchupEnabled
                // v1.7.x: inherit the connected user's assigned Channel
                // Profile id(s) so the child-safety channel filter applies
                // the same way on this device. Absent in the payload
                // defaults to "" (no profile = show all) via deserialize.
                newServer.dispatcharrChannelProfileIDs = remote.dispatcharrChannelProfileIDs
                // Task #189: inherit the user-chosen Channel Profile.
                newServer.dispatcharrSelectedProfileID = remote.dispatcharrSelectedProfileID
                // Catch-up: inherit the guide-history retention setting.
                newServer.epgRetentionDays = remote.epgRetentionDays
                remote.applyPlaylistSettings(to: newServer)
                // Queue credential writes for after the merge: an old record's
                // copy, only where the Keychain has none.
                pendingCredentials += SyncManager.shared.credentialsToAdopt(remote)
                didMutate = true
                modelContext.insert(newServer)
                inserted.append(newServer)
                liveAfter.insert(remote.id.uuidString)
                SyncManager.shared.noteServerAdopted(newServer, changedAt: remote.knownChangedAt)
                DebugLogger.shared.log("SyncManager: added server \(remote.name) from iCloud (active=\(shouldActivate), hasCreds=\(!remote.password.isEmpty || !remote.apiKey.isEmpty))",
                                       category: "Sync", level: .info)
            }
        }

        // Check for servers deleted on other devices.
        //
        // v1.7.x defense-in-depth fix paired with `SyncManager.pushServers`'s
        // schedule-time `lastPushTime` stamp: a freshly-added local server
        // (still inside the 2-second push debounce window OR with a stale
        // bounce-back-guard timestamp that let a foreign KVS notification
        // through) must NOT be deleted just because the in-flight remote
        // payload pre-dates this device's push. The user's intent is
        // "I just added this server", and there is no scenario where a server
        // created in the last few seconds was legitimately "deleted on
        // another device" because the cross-device propagation alone
        // takes longer than the freshness threshold. Skipping the delete
        // gives `pushServers`' debounced work a chance to catch up and
        // write the new server to KVS, after which subsequent merges
        // see a consistent state.
        //
        // Threshold: 10 seconds. Comfortably longer than the 2.0s push
        // debounce, the typical end-to-end iCloud KVS propagation
        // latency (sub-second on Apple's backbone in practice but can
        // spike to a few seconds under congestion), and any reasonable
        // multi-step Add Server flow's tail (saveCredentialsSynced runs
        // on the next run loop, but the user might have tapped Save and
        // had the modal dismiss animation in flight). Short enough that
        // a server legitimately deleted on another device WHILE this
        // device was offline still gets cleaned up on the next sync.
        // The createdAt is preserved from the original insert, so the
        // 10s window is measured from when the server was first added,
        // not from when this merge runs.
        let remoteIDs = Set(remoteServers.map { $0.id })
        let now = Date()
        // One server account is one playlist (playlist-identity-spec.md): a
        // row's identity from its own facts, else from its iCloud record or
        // the key this merge adopted for it (fingerprints only, never keys).
        let remoteByID = Dictionary(remoteServers.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        var pendingKeys: [String: String] = [:]
        for c in pendingCredentials where c.key.hasPrefix("apiKey_") { pendingKeys[String(c.key.dropFirst(7))] = c.value }
        func identity(_ s: ServerConnection) -> PlaylistIdentity.Row {
            var r = SyncManager.shared.playlistIdentityRow(s)
            if let rem = remoteByID[r.id] {
                if r.username.isEmpty { r.username = rem.accountUsername.isEmpty ? rem.username : rem.accountUsername }
                if r.apiKeyFP.isEmpty { r.apiKeyFP = PlaylistIdentity.keyFingerprint(rem.apiKey) }
            }
            if r.apiKeyFP.isEmpty, let k = pendingKeys[r.id] { r.apiKeyFP = PlaylistIdentity.keyFingerprint(k) }
            return r
        }
        var goneIDs = Set<String>()

        var toDelete: [(ServerConnection, TimeInterval?, Double)] = []
        for local in servers where !remoteIDs.contains(local.id) && !local.isGone {
            // A replace mirrors the cloud. Otherwise only a newer deletion time,
            // or an older build's absence after a pull recorded what iCloud
            // had, deletes; with no record yet nothing is deleted for being absent.
            let removedAt: TimeInterval? = {
                if case .removed(let t)? = plan.picks[local.id.uuidString] { return t }
                return nil
            }()
            let deletes = replace ? !remoteServers.isEmpty
                : (removedAt != nil || plan.picks[local.id.uuidString] == .gone)
            guard deletes else { continue }
            let ageSeconds = now.timeIntervalSince(local.createdAt)
            if ageSeconds < 10 && !replace {
                // v1.7.x: caught a near-miss. The race we're guarding
                // against (FINDING 1 in the v1.7.0 multi-server-add
                // bug investigation): a foreign KVS notification fires
                // during the local push debounce, the bounce-back
                // guard fails because lastPushTime is stale, and we
                // arrive here with a JUST-ADDED local server about
                // to be wrongly deleted. File-backed log so users
                // who hit this can ship us a forensic trail.
                DebugLogger.shared.log(
                    "SyncManager: SKIPPED delete of server \(local.name) (too young: \(String(format: "%.1f", ageSeconds))s old, threshold 10s, remoteCount=\(remoteServers.count)). Race-guard prevented data loss; the push debounce will catch up.",
                    category: "Sync",
                    level: .warning
                )
                continue
            }
            // Another device merged away the playlist this one merged into: keep it.
            if !replace, SyncManager.shared.keepMergedWinner(local.id.uuidString) { continue }
            toDelete.append((local, removedAt, ageSeconds))
        }
        let deletingIDs = Set(toDelete.map { $0.0.id })
        var live = servers.filter { !$0.isGone && !deletingIDs.contains($0.id) } + inserted
        for (local, removedAt, ageSeconds) in toDelete {
            let id = local.id.uuidString
            let row = identity(local)
            if !replace, let twin = live.first(where: { PlaylistIdentity.sameAccount(identity($0), row) }) {
                // Deleted elsewhere because it was merged into its twin: its data moves here too.
                performPlaylistMerge(loser: local, into: twin, servers: servers, modelContext: modelContext,
                                     winnerPendingApiKey: pendingKeys[twin.id.uuidString] ?? "")
            } else {
                local.deleteCredentialsFromKeychain()
                ProfileManager.shared.playlistDeleted(id)
                modelContext.delete(local)
                DebugLogger.shared.log(
                    "SyncManager: deleted server \(local.name) (\(replace ? "absent from the cloud copy the user pulled" : "removed on another device"), age=\(String(format: "%.1f", ageSeconds))s, remoteCount=\(remoteServers.count))",
                    category: "Sync",
                    level: .info
                )
            }
            didMutate = true
            goneIDs.insert(id)
            liveAfter.remove(id)
            if let removedAt { removedApplied[id] = removedAt }
        }
        // Duplicates left (the same account under two ids) collapse into one:
        // the newest change time wins, a tie keeps the smaller id.
        if !replace {
            let losers = PlaylistIdentity.losers(live.map(identity))
            for (lid, wid) in losers.sorted(by: { $0.key < $1.key }) {
                guard let l = live.first(where: { $0.id.uuidString == lid }),
                      let w = live.first(where: { $0.id.uuidString == wid }) else { continue }
                performPlaylistMerge(loser: l, into: w, servers: servers, modelContext: modelContext,
                                     winnerPendingApiKey: pendingKeys[wid] ?? "")
                live.removeAll { $0.id.uuidString == lid }
                didMutate = true
                goneIDs.insert(lid)
                liveAfter.remove(lid)
                removedApplied[lid] = now.timeIntervalSince1970
            }
            if !losers.isEmpty { debugLog("[SYNC] playlists: \(losers.count) duplicate(s) of one server account merged") }
        }
        // A merged-away or deleted playlist's adopted credentials are never written.
        pendingCredentials.removeAll { c in goneIDs.contains { c.key.hasSuffix("_\($0)") } }

        SyncManager.shared.noteServersMerged(remote: remoteServers, liveAfter: liveAfter, removedApplied: removedApplied)

        // Equal-value guard: no write, no save, no @Query republish, so the
        // server merge can no longer rebuild the tab tree.
        if didMutate {
            try? modelContext.save()
        } else {
            debugLog("🟢 RootView: merge changed nothing, skipping save")
        }

        // Save credentials to Keychain (must stay on main thread, Security
        // framework can trigger dispatch_assert_queue when called off-main).
        //
        // v1.6.8 (Codex D1): also write to the iCloud-synchronizable
        // Keychain so a credential merged in from one device propagates
        // to every other device on the same Apple ID without going
        // through the KVS plaintext path. The local-only write stays
        // for the case where the user later disables iCloud Sync,
        // they still need a copy of their credentials on this device.
        // `effectivePassword` / `effectiveApiKey` already resolve the
        // right copy for the current sync mode, so the dual write is
        // invisible to readers. v1.6.7 devices keep working because we still
        // include plaintext in the KVS payload (see
        // `SyncManager.serialize`); the KVS plaintext gets phased out
        // in v1.7.x once the v1.6.7 install base has rolled forward.
        for cred in pendingCredentials {
            debugLog("🔑 Saving credential: \(cred.key)")
            // A key from iCloud replaces this device's: calls still carrying
            // the old key (built earlier, or waiting at launch) go out with
            // the new one, and a hold on the old key is lifted.
            if cred.key.hasPrefix("apiKey_") {
                let old = ServerConnection.resolveCredential(key: cred.key, fallback: "")
                if !old.isEmpty, old != cred.value {
                    // To the playlist's addresses as merged (never an address it left).
                    let pid = UUID(uuidString: String(cred.key.dropFirst("apiKey_".count)))
                    DispatcharrRequestGate.shared.noteKeyReplaced(old: old, new: cred.value,
                                                                  routes: DispatcharrKeyBroker.routes(serverID: pid))
                    if DispatcharrRequestGate.shared.isKeyRejected(old) {
                        DispatcharrRequestGate.shared.clearPlaylist(String(cred.key.dropFirst("apiKey_".count)))
                    }
                }
            }
            KeychainHelper.save(cred.value, for: cred.key)
            KeychainHelper.save(cred.value, for: cred.key, synchronizable: true)
        }
        if !pendingCredentials.isEmpty {
            debugLog("🔑 All \(pendingCredentials.count) credentials saved (local + iCloud)")
        }
        // A merged state with playlists but none active: the first in the list.
        if ActivePlaylistHeal.ensure((try? modelContext.fetch(FetchDescriptor<ServerConnection>())) ?? [],
                                     modelContext: modelContext, reason: "iCloud merge") != nil {
            SyncManager.shared.pushServers(((try? modelContext.fetch(FetchDescriptor<ServerConnection>())) ?? []).filter { !$0.isGone })
        }
        // Launch: the iCloud credential merge ran; API calls held for it go.
        if CredentialMergeBarrier.shared.isArmed {
            CredentialMergeBarrier.shared.release()
            debugLog("[SYNC] launch credential merge done; held API calls go now")
        }
    }
}

/// Exit-path cleanup for Live Rewind and the catch-up spool (2026-11-08:
/// 43.64 GB of rewind folders orphaned by closing the Mac window or quitting
/// built up between launches). On terminate, and when the last scene
/// disconnects (macOS window close, iPadOS scene discard), every session is
/// ended and its folder deleted. An abrupt quit skips this; the launch sweep
/// then removes everything the dead process left behind.
enum RewindExitSweep {
    nonisolated(unsafe) private static var installed = false

    @MainActor static func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { run(reason: "terminate") }
        }
        NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { note in
            let gone = note.object as? UIScene
            MainActor.assumeIsolated {
                // Another window (or a CarPlay scene) still running: its
                // playback may own a session, so leave everything alone.
                let remaining = UIApplication.shared.connectedScenes.filter { $0 !== gone }
                guard remaining.isEmpty else { return }
                run(reason: "scene disconnect")
            }
        }
    }

    @MainActor private static func run(reason: String) {
        LiveChannelRetention.shared.stopAll(reason: reason)
        LiveRewindEngine.shared.stopSession()
        RewindDiskGovernor.shared.purgeAllForExit(reason: reason)
    }
}

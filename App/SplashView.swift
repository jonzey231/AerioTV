import SwiftUI
import UIKit
import Combine

// MARK: - Splash View
// Single SwiftUI layout for all platforms. Sizing adapts via compile-time
// platform flags (#if os) and, on iOS/iPadOS, the horizontal size class
// so iPhones and iPads each get proportionate logo/text sizes.
//
// How long it stays up is LaunchSplash's call (below), not this view's.

struct SplashView: View {
    var body: some View {
        UniversalSplashView()
    }
}

// MARK: - Launch Splash Release

/// When the launch splash ends (2026-12-21, Android parity). It used to be a
/// fixed 2.8 s timer that hid a guide which was often ready sooner. Now the
/// app lays out under the splash from the first frame, and the splash ends
/// as soon as there is something to look at:
///
/// - the guide's first rows, or the channel list's first rows, are drawn;
/// - Live TV shows a notice instead (an empty group, no channels, no
///   servers, a connection error), but never on its loading notice;
/// - the first screen is not the guide: the welcome screen, the player
///   (Resume Last Channel, a channel link), a default tab other than Live TV,
///   a Settings link;
/// - the person must act: the launch PIN pad, the Apple TV profile picker,
///   the held sign-in prompt or form.
///
/// 2.8 s stays the longest it can last, its fade included, so no launch is
/// slower than before. Release happens once per process: a scene that starts
/// later (another iPad window, a return from the background) shows no splash.
///
/// The splash lives in its own window just above the app's, so a sheet, alert
/// or cover the app raises during launch stays under it instead of covering
/// the logo; the launch PIN window (`.alert + 1`) is still above it. The
/// window never becomes key: alerts and focus stay with the app's own window.
@MainActor
final class LaunchSplash: ObservableObject {
    static let shared = LaunchSplash()
    private init() {}

    /// The longest the splash can last, the fade out included (the old fixed length).
    static let cap: TimeInterval = 2.8
    /// The fade out once it is released.
    static let fade: TimeInterval = 0.25

    @Published private(set) var released = false

    private var startedAt: CFAbsoluteTime?
    private var capTask: Task<Void, Never>?
    private var windows: [ObjectIdentifier: UIWindow] = [:]
    private var bag: [AnyCancellable] = []

    /// Ends the splash. Safe to call from anywhere on the main actor, any
    /// number of times: only the first call counts, and it logs one line.
    static func release(_ reason: String) {
        shared.release(reason)
    }

    /// Puts the splash up on every app scene that lacks it, unless it was
    /// already released in this process. Called from each scene's root view.
    func start() {
        guard !released else { return }
        if startedAt == nil {
            startedAt = CFAbsoluteTimeGetCurrent()
            debugLog("[SPLASH] up: ends on the first screen with something to look at, at most \(Self.cap)s")
            capTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((Self.cap - Self.fade) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.release("nothing ready by the \(Self.cap)s cap")
            }
            observe()
        }
        showWindows()
    }

    private func release(_ reason: String) {
        guard !released else { return }
        released = true
        capTask?.cancel()
        capTask = nil
        bag.removeAll()
        if let startedAt {
            let ms = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            debugLog("[SPLASH] released after \(ms) ms: \(reason)")
        } else {
            debugLog("[SPLASH] released before it went up: \(reason)")
        }
        let gone = Array(windows.values)
        windows.removeAll()
        guard !gone.isEmpty else { return }
        UIView.animate(withDuration: Self.fade, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            for w in gone { w.alpha = 0 }
        } completion: { _ in
            for w in gone { w.isHidden = true }
        }
    }

    /// Releases that come from app state rather than a view on screen.
    private func observe() {
        let pm = ProfileManager.shared
        pm.$launchGate.combineLatest(pm.$launchPicker)
            .receive(on: RunLoop.main)
            .sink { gate, picker in
                if gate != nil { LaunchSplash.release("launch PIN pad") }
                else if picker != nil { LaunchSplash.release("profile picker") }
            }
            .store(in: &bag)
        NowPlayingManager.shared.$playingItem
            .receive(on: RunLoop.main)
            .sink { item in if item != nil { LaunchSplash.release("player opened") } }
            .store(in: &bag)
        PlayerSession.shared.$mode
            .receive(on: RunLoop.main)
            .sink { mode in if mode != .idle { LaunchSplash.release("player opened") } }
            .store(in: &bag)
    }

    /// The app's own scenes (not CarPlay, not an external display) on screen.
    private var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication
                && $0.activationState != .unattached && $0.activationState != .background }
    }

    private func showWindows() {
        for scene in scenes where windows[ObjectIdentifier(scene)] == nil {
            let host = SplashHostingController(rootView: SplashWindowRoot())
            // Black from its first frame, before SwiftUI draws the splash.
            host.view.backgroundColor = .black
            let w = UIWindow(windowScene: scene)
            // Above the app's window and whatever it presents; below the
            // launch PIN window (.alert + 1).
            w.windowLevel = .normal + 1
            w.rootViewController = host
            w.accessibilityViewIsModal = true
            // Not key: alerts and focus stay with the app's window. It still
            // takes the touches on screen, as the splash always did.
            w.isHidden = false
            windows[ObjectIdentifier(scene)] = w
        }
    }
}

/// The splash in its own window: the app root's text scale applies there too.
private struct SplashWindowRoot: View {
    @AppStorage(TextScale.key) private var textScale: Double = TextScale.defaultValue
    var body: some View {
        SplashView().aerioTextScaleRoot(textScale)
    }
}

/// Light status bar text over the black splash.
private final class SplashHostingController: UIHostingController<SplashWindowRoot> {
    #if os(iOS)
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    #endif
}

// MARK: - Universal Splash

private struct UniversalSplashView: View {
    @State private var opacity: Double = 0.0

    /// On iOS/iPadOS, compact = iPhone, regular = iPad.
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer()

                Image("AerioLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: logoSize, height: logoSize)
                    .clipShape(RoundedRectangle(cornerRadius: logoCornerRadius,
                                               style: .continuous))
                    .shadow(color: Color(hex: "1AC4D8").opacity(0.55),
                            radius: shadowRadius,
                            y: logoSize * 0.075)
                    .padding(.bottom, logoBottomPad)

                Text("AerioTV")
                    .scaledFont(.system(size: titleSize, weight: .bold, design: .rounded))
                    .foregroundColor(.white)

                Text("Live TV  ·  Movies  ·  Series")
                    .scaledFont(.system(size: subtitleSize, weight: .light))
                    .foregroundColor(Color(hex: "1AC4D8"))
                    .padding(.top, subtitleTopPad)

                Spacer()
            }
        }
        .opacity(opacity)
        .onAppear {
            withAnimation(.easeIn(duration: 0.4)) { opacity = 1.0 }
        }
    }

    // MARK: - Per-Platform Metrics

    private var logoSize: CGFloat {
        #if os(tvOS)
        return 160
        #elseif os(macOS)
        return 120
        #else
        return sizeClass == .compact ? 100 : 130   // iPhone : iPad
        #endif
    }

    private var logoCornerRadius: CGFloat {
        #if os(tvOS)
        return 32
        #elseif os(macOS)
        return 24
        #else
        return sizeClass == .compact ? 20 : 28     // iPhone : iPad
        #endif
    }

    private var titleSize: CGFloat {
        #if os(tvOS)
        return 72
        #elseif os(macOS)
        return 58
        #else
        return sizeClass == .compact ? 50 : 64     // iPhone : iPad
        #endif
    }

    private var subtitleSize: CGFloat {
        #if os(tvOS)
        return 28
        #elseif os(macOS)
        return 22
        #else
        return sizeClass == .compact ? 18 : 24     // iPhone : iPad
        #endif
    }

    private var logoBottomPad: CGFloat {
        #if os(tvOS)
        return 40
        #elseif os(macOS)
        return 30
        #else
        return sizeClass == .compact ? 24 : 32     // iPhone : iPad
        #endif
    }

    private var subtitleTopPad: CGFloat {
        #if os(tvOS)
        return 12
        #else
        return 10
        #endif
    }

    private var shadowRadius: CGFloat {
        #if os(tvOS)
        return 40
        #elseif os(macOS)
        return 28
        #else
        return sizeClass == .compact ? 20 : 30     // iPhone : iPad
        #endif
    }
}

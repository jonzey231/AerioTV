import AVKit
import SwiftUI

/// One title to play and where to start, in milliseconds.
struct PlexPlayTarget: Identifiable, Equatable {
    let item: ServerItem
    let startMs: Int64
    /// Start Over: at the beginning, wherever the title was left.
    var fromStart = false
    var id: String { "\(item.ratingKey)@\(startMs)" }
}

/// Plays one Plex title with the system player and keeps Plex told where this account is: every
/// 10 seconds, on pause and on stop. If the file cannot play here it asks Plex to convert it once;
/// if Plex refuses, it says why in plain words. The playlist's copy of the title, when there is one,
/// moves along, so the title is at one place wherever it is played.
@MainActor
final class PlexPlaybackController: ObservableObject {
    /// True while a Plex title is open in the player. The app's own player state does not see it,
    /// so background work checks this too (MediaServerManager.playbackActive).
    private(set) static var isPlaying = false

    let player = AVPlayer()
    @Published private(set) var failure: String?
    @Published private(set) var starting = true
    @Published private(set) var quality = Quality.original
    /// Why the quality just changed by itself.
    @Published private(set) var qualityNote: String?
    @Published private(set) var showSkipIntro = false
    private var intro: IntroMarker?
    private var stalls = StallWatch()
    private var qualityChosen = false
    private var ticker: Task<Void, Never>?
    /// Where the next item starts, when the stream is swapped mid-title.
    private var resumeMs: Int64 = 0

    private var item: ServerItem
    /// Who was signed in when it opened: what is watched is told as them, or not at all.
    private var account: ServerWatch.Account?
    private let startMs: Int64
    private let fromStart: Bool
    /// The playlist's copy of what is playing.
    private var playlistCopy: MediaPlaylistWatch.PlaylistCopy?
    private var copyMovedAt = Date.distantPast
    /// As seldom as the app's own player saves: every save redraws whatever lists progress.
    private static let moveCopyEvery: TimeInterval = 30
    private let sessionId = UUID().uuidString
    private var transcoding = false
    /// The server being told to stop converting: the next stream waits for it.
    private var ending: Task<Void, Never>?
    /// Counts the streams asked for, so one overtaken by another or by leaving is let go.
    private var loads = 0
    /// Whether the server has been told of this playback, so it is also told where it ended.
    private var told = false
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var stopped = false
    private var seeked = false

    init(item: ServerItem, startMs: Int64, fromStart: Bool = false) {
        self.item = item
        self.startMs = startMs
        self.fromStart = fromStart
    }

    func start() async {
        guard !stopped else { return }
        Self.isPlaying = true
        if account == nil { account = MediaServerManager.shared.watchAccount }
        // The list may not carry the file; the title's own record does.
        if item.partKey == nil, let full = await MediaServerManager.shared.fullItem(item.ratingKey) { item = full }
        resumeMs = startMs
        playlistCopy = await MediaPlaylistWatch.shared.playlistCopy(of: item)
        // The playlist's copy was watched since the server last saw this one: go on from there.
        if !fromStart, let left = playlistCopy.flatMap({ WatchProgressManager.place(of: $0) }),
           let later = PlaylistCopyRules.resume(left.place, updatedMs: left.updatedMs, serverDurationMs: item.durationMs,
                                                serverSeenSec: item.lastViewedAt) {
            resumeMs = later
        }
        guard !stopped else { return }
        await load(transcode: false)
        guard !stopped else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self?.tick()
            }
        }
        intro = await MediaServerManager.shared.session(for: item.ratingKey)?.introMarker(item.ratingKey)
    }

    func skipIntro() {
        guard let intro else { return }
        stalls.reset(nowMs: Self.nowMs)
        showSkipIntro = false
        player.seek(to: CMTime(value: intro.endMs, timescale: 1000))
    }

    /// The viewer picks a quality, which ends the automatic changes.
    func pick(_ choice: Quality) {
        qualityChosen = true
        qualityNote = nil
        guard choice != quality else { return }
        Task { await switchTo(choice) }
    }

    private static var nowMs: Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }

    private func tick() async {
        guard !stopped else { return }
        showSkipIntro = intro?.covers(positionMs) ?? false
        guard !qualityChosen, failure == nil else { return }
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        guard stalls.tick(nowMs: Self.nowMs, buffering: waiting, wantsToPlay: player.timeControlStatus != .paused),
              let lower = Quality.below(quality) else { return }
        await switchTo(lower)
        qualityNote = "Lowered quality to keep playing: \(lower.label)"
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self?.qualityNote = nil
        }
    }

    private func switchTo(_ choice: Quality) async {
        resumeMs = positionMs > 0 ? positionMs : resumeMs
        stalls.reset(nowMs: Self.nowMs, started: false)
        quality = choice
        await load(transcode: choice != .original)
    }

    /// Tells the server to stop converting what was playing, when it was.
    @discardableResult
    private func endConversion() -> Task<Void, Never>? {
        if transcoding {
            transcoding = false
            let key = item.ratingKey
            ending = Task { await MediaServerManager.shared.endTranscode(key) }
        }
        return ending
    }

    private func load(transcode: Bool) async {
        loads += 1
        let number = loads
        let manager = MediaServerManager.shared
        // The next stream goes by the same play session, so the last one has to be over first. Its
        // item goes before that: a part it asked for late would start the conversion again.
        if transcoding {
            seeked = false
            player.replaceCurrentItem(with: nil)
        }
        await endConversion()?.value
        guard number == loads, !stopped else { return }
        let found = await manager.playbackSource(for: item, transcode: transcode, sessionId: sessionId,
                                                 maxKbps: quality.maxKbps ?? 20_000)
        guard number == loads, !stopped else {
            if stopped && transcode { await manager.endTranscode(item.ratingKey) }
            return
        }
        guard let source = found else {
            failure = "\(ServerRef.label(of: item.ratingKey)) could not be reached. Check that the server is on and try again."
            starting = false
            return
        }
        transcoding = transcode
        seeked = false
        let asset = AVURLAsset(url: source.url, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers])
        let playerItem = AVPlayerItem(asset: asset)
        statusObserver = playerItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            switch observed.status {
            case .readyToPlay:
                Task { @MainActor [weak self] in self?.becameReady(number) }
            case .failed:
                let nsError = observed.error as NSError?
                let domain = nsError?.domain ?? ""
                let http = observed.errorLog()?.events.map(\.errorStatusCode).first(where: { $0 != 0 }) ?? 0
                Task { @MainActor [weak self] in self?.failed(number, domain: domain, http: http) }
            default:
                break
            }
        }
        player.replaceCurrentItem(with: playerItem)
        installObservers()
        failure = nil
        player.play()
    }

    private func becameReady(_ number: Int) {
        guard number == loads else { return }
        starting = false
        guard !seeked else { return }
        seeked = true
        if resumeMs > 0 {
            player.seek(to: CMTime(value: resumeMs, timescale: 1000))
        }
    }

    private func failed(_ number: Int, domain: String, http: Int) {
        // A stream being replaced may break off as the server stops converting it.
        guard number == loads, !stopped else { return }
        // A network failure is not a format failure: only the second is fixed by converting.
        let cannotPlayHere = domain != NSURLErrorDomain
        switch MediaServerManager.shared.currentSession(for: item.ratingKey)?.fixFor(cannotPlayHere: cannotPlayHere, httpStatus: http, alreadyTranscoding: transcoding) {
        case .useTranscode?:
            Task { await load(transcode: true) }
        case .explain(let text)?:
            failure = text
            starting = false
        case nil:
            failure = "This title could not be played. Check the connection to \(ServerRef.label(of: item.ratingKey)) and try again."
            starting = false
        }
    }

    private func installObservers() {
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.report(state: "playing") }
            }
        }
        if rateObserver == nil {
            rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
                guard observed.timeControlStatus == .paused else { return }
                Task { @MainActor [weak self] in self?.report(state: "paused") }
            }
        }
    }

    private var positionMs: Int64 {
        let s = player.currentTime().seconds
        return s.isFinite && s > 0 ? Int64(s * 1000) : 0
    }

    private var durationMs: Int64 {
        let s = player.currentItem?.duration.seconds ?? 0
        return s.isFinite && s > 0 ? Int64(s * 1000) : item.durationMs
    }

    private func report(state: String) {
        guard !starting, !stopped, positionMs > 0 else { return }
        told = true
        MediaServerManager.shared.report(WatchedTitle(item), state: state, positionMs: positionMs, durationMs: durationMs, as: account)
        if state != "playing" || Date().timeIntervalSince(copyMovedAt) >= Self.moveCopyEvery {
            movePlaylistCopy(positionMs: positionMs, durationMs: durationMs)
        }
    }

    private func movePlaylistCopy(positionMs: Int64, durationMs: Int64) {
        guard let playlistCopy else { return }
        copyMovedAt = Date()
        WatchProgressManager.moveAlong(playlistCopy, positionMs: positionMs, durationMs: durationMs)
    }

    /// Leaving the player: tell Plex where it stopped.
    func stop() {
        guard !stopped else { return }
        stopped = true
        Self.isPlaying = false
        ticker?.cancel()
        ticker = nil
        // Left while one stream was taking another's place: it ended where the last one was.
        let item = self.item, pos = told && !seeked ? resumeMs : positionMs, dur = durationMs, wasPlaying = !starting || failure == nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObserver = nil
        rateObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if wasPlaying && pos > 0 {
            MediaServerManager.shared.report(WatchedTitle(item), state: "stopped", positionMs: pos, durationMs: dur, as: account)
            movePlaylistCopy(positionMs: pos, durationMs: dur)
        } else {
            // Nothing was reported, so no stop says that the conversion is over.
            endConversion()
        }
    }
}

struct PlexPlayerView: View {
    @StateObject private var controller: PlexPlaybackController
    @Environment(\.dismiss) private var dismiss

    init(target: PlexPlayTarget) {
        _controller = StateObject(wrappedValue: PlexPlaybackController(item: target.item, startMs: target.startMs, fromStart: target.fromStart))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if os(tvOS)
            TVPlayer(controller: controller, showSkipIntro: controller.showSkipIntro, quality: controller.quality)
                .ignoresSafeArea()
            #else
            VideoPlayer(player: controller.player)
                .ignoresSafeArea()
            VStack {
                HStack {
                    Spacer()
                    Menu {
                        ForEach(Quality.all) { q in
                            Button { controller.pick(q) } label: {
                                if q == controller.quality { Label(q.label, systemImage: "checkmark") } else { Text(q.label) }
                            }
                        }
                    } label: {
                        Text("Quality").font(.callout.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                Spacer()
                if controller.showSkipIntro {
                    HStack {
                        Spacer()
                        Button("Skip Intro") { controller.skipIntro() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.bottom, 80)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 60)
            #endif
            if let note = controller.qualityNote {
                VStack {
                    Text(note).font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 40)
            }
            if controller.starting && controller.failure == nil {
                ProgressView().scaleEffect(1.6)
            }
            if let text = controller.failure {
                VStack(spacing: 20) {
                    Text(text).multilineTextAlignment(.center)
                    Button("Close") { dismiss() }
                }
                .padding(32)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding(40)
            }
        }
        .task { await controller.start() }
        .onDisappear { controller.stop() }
    }
}

#if os(tvOS)
/// The system player, with Skip Intro as its own contextual button and Quality in the transport bar,
/// where the remote can reach them.
private struct TVPlayer: UIViewControllerRepresentable {
    let controller: PlexPlaybackController
    let showSkipIntro: Bool
    let quality: Quality

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let view = AVPlayerViewController()
        view.player = controller.player
        return view
    }

    func updateUIViewController(_ view: AVPlayerViewController, context: Context) {
        view.contextualActions = showSkipIntro
            ? [UIAction(title: "Skip Intro") { [weak controller] _ in controller?.skipIntro() }]
            : []
        view.transportBarCustomMenuItems = [UIMenu(title: "Quality", image: UIImage(systemName: "speedometer"),
            children: Quality.all.map { q in
                UIAction(title: q.label, state: q == quality ? .on : .off) { [weak controller] _ in controller?.pick(q) }
            })]
    }
}
#endif

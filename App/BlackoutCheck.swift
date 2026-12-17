import AVFoundation
import CoreImage
import SwiftUI
import Vision

// MARK: - Blackout check, the player's side
//
// Walks a channel's other feeds when one shows a blackout slate. Every account
// can do it: each feed is played directly by its stream_hash, so there is no
// change_stream call and nobody else watching the channel is moved. The rules
// live in Shared/BlackoutLogic.swift. AVPlayer tiles only (the mpv fallback
// engine exposes no frames here).

/// The AVPlayer behind each tile, so a frame can be read off it.
final class BlackoutPlayers: @unchecked Sendable {
    static let shared = BlackoutPlayers()
    private let lock = NSLock()
    private let players = NSMapTable<NSString, AVPlayer>.strongToWeakObjects()

    func register(_ tileID: String, _ player: AVPlayer) {
        lock.withLock { players.setObject(player, forKey: tileID as NSString) }
    }

    func player(for tileID: String) -> AVPlayer? {
        lock.withLock { players.object(forKey: tileID as NSString) }
    }
}

@MainActor
final class BlackoutCheck: ObservableObject {
    static let shared = BlackoutCheck()
    /// Device-local, off by default. The menu row works whatever this says.
    static let autoDetectKey = "autoDetectBlackouts"
    static let menuTitle = "Blackout detected"
    static let menuSymbol = "eye.slash"

    /// The tile the menu row is offered for: set only once its channel is
    /// known to have two or more playable feeds.
    @Published private(set) var offeredTileID: String?
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    private var tracker = BlackoutFeedTracker()
    private var feeds: [BlackoutFeed] = []
    private var tileID: String?
    private var channelID: String?
    private var runTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?
    private let imageContext = CIContext()

    private init() {}

    func canCheck(tileID: String?) -> Bool {
        tileID != nil && offeredTileID == tileID && !busy
    }

    // MARK: Lifecycle

    /// Runs for as long as the player shows `tile` on the same channel.
    func watch(tile: MultiviewTile) async {
        detach()
        if !BlackoutPin.shared.isPinned(tile.item.id) { BlackoutPin.shared.clear() }
        tileID = tile.id
        channelID = tile.item.id

        guard tile.kind == .live,
              let server = ChannelStore.shared.activeServer,
              let pk = tile.item.dispatcharrChannelID,
              let api = SwitchStreamFlow.makeAPI(server: server) else { return }

        // Asked for as playback starts, when a slow or waking server can miss
        // it. One miss must not hide the menu row for the whole channel.
        var fetched: [DispatcharrStream]?
        for delay in [0, 5, 15] where fetched == nil {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            fetched = try? await api.getChannelStreams(channelID: pk)
            if fetched == nil { debugLog("[BLACKOUT] feed list request failed") }
        }
        guard let streams = fetched, !Task.isCancelled else { return }
        let list = streams.compactMap { s -> BlackoutFeed? in
            guard let hash = s.streamHash, !hash.isEmpty else { return nil }
            return BlackoutFeed(id: s.id, name: s.name ?? "Stream \(s.id)", hash: hash)
        }
        guard list.count >= 2 else { return }
        feeds = list
        offeredTileID = tile.id

        if UserDefaults.standard.bool(forKey: Self.autoDetectKey) {
            await autoCheck()
        }
    }

    /// The channel changed, or the player closed.
    func detach() {
        runTask?.cancel()
        runTask = nil
        feeds = []
        offeredTileID = nil
        tileID = nil
        channelID = nil
        busy = false
        say(nil)
    }

    /// Something else re-pointed the tile (a LAN/WAN re-tune): drop the pin.
    func tileURLChanged(_ url: URL) {
        guard let pin = BlackoutPin.shared.current, pin.channelID == channelID,
              url != pin.url, !busy else { return }
        BlackoutPin.shared.clear()
    }

    /// The menu row.
    func request() {
        guard !busy, offeredTileID != nil else { return }
        runTask?.cancel()
        runTask = Task { await self.run(preSample: nil, auto: false) }
    }

    // MARK: The walk

    private var tile: MultiviewTile? {
        MultiviewStore.shared.tiles.first { $0.id == tileID && $0.item.id == channelID }
    }

    /// Only a picture that does not move is read for words, and only a notice
    /// or a blank screen starts the walk.
    private func autoCheck() async {
        let deadline = Date().addingTimeInterval(30)
        while !isPlaying() {
            guard Date() < deadline, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, !busy, let sample = await sampleNow() else { return }
        guard BlackoutJudge.isStill(sample.frames) else {
            debugLog("[BLACKOUT] moving picture, left alone")
            return
        }
        let text = await sample.readText()
        let verdict = BlackoutJudge.judge(sample.frames, noticeText: text, reference: nil)
        debugLog("[BLACKOUT] still picture: \(text?.count ?? -1) characters read, verdict \(verdict)")
        guard !Task.isCancelled, !busy, case .blackout(let reason) = verdict else { return }
        debugLog("[BLACKOUT] auto-detected (\(reason))")
        await run(preSample: sample, auto: true)
    }

    private func run(preSample: FrameSample?, auto: Bool) async {
        guard !busy, let tile, let channelID, feeds.count >= 2 else { return }
        busy = true
        defer { if self.channelID == channelID { busy = false } }

        say(auto ? "Blackout detected. Trying another feed..." : "Checking the picture...")
        var sample = preSample
        if sample == nil { sample = await sampleNow() }
        guard !Task.isCancelled else { return }
        guard let reference = sample?.frames.first else {
            say("Can't read the picture right now. Try again in a moment.", for: 6)
            return
        }
        let pin = BlackoutPin.shared.isPinned(channelID) ? BlackoutPin.shared.current : nil
        let original = pin?.original ?? tile.streamURL
        var marks = tracker
        let result = await BlackoutWalker.walk(
            channelID: channelID, feeds: feeds, currentFeedID: pin?.feedID,
            reference: reference, tracker: &marks,
            ports: Ports(owner: self, channelID: channelID, original: original))
        tracker = marks
        guard !Task.isCancelled else { return }
        switch result {
        case .found(let feed, let skipped):
            debugLog("[BLACKOUT] playing feed \(feed.id) after skipping \(skipped.count)")
            say("Playing \(feed.name)", for: 5)
        case .allBlackedOut:
            debugLog("[BLACKOUT] every feed is blacked out")
            BlackoutPin.shared.clear()
            _ = MultiviewStore.shared.setLiveFeedURL(tileID: tile.id, url: original)
            say("All streams are blacked out for this channel.", for: 10)
        case .notCheckable:
            say("Can't read the picture right now. Try again in a moment.", for: 6)
        }
    }

    private struct Ports: BlackoutWalkPorts {
        let owner: BlackoutCheck
        let channelID: String
        let original: URL

        func sample() async -> FrameSample? { await owner.sampleNow() }

        func play(_ feed: BlackoutFeed) async -> Bool {
            guard !Task.isCancelled, let tile = owner.tile,
                  let string = BlackoutFeedURL.forHash(original.absoluteString, feed.hash),
                  let url = URL(string: string) else { return false }
            let previous = BlackoutPlayers.shared.player(for: tile.id)?.currentItem
            // Pin first: the tile's source change reads it.
            BlackoutPin.shared.pin(channelID: channelID, feedID: feed.id, original: original, url: url)
            _ = MultiviewStore.shared.setLiveFeedURL(tileID: tile.id, url: url)
            debugLog("[BLACKOUT] playing feed \(feed.id) directly")
            return await owner.awaitPicture(replacing: previous)
        }

        func progress(position: Int, total: Int, feed: BlackoutFeed) {
            owner.say("Checking feed \(position) of \(total): \(feed.name)")
        }
    }

    // MARK: Picture

    private func isPlaying() -> Bool {
        guard let tileID, let player = BlackoutPlayers.shared.player(for: tileID) else { return false }
        return player.currentItem?.status == .readyToPlay && player.timeControlStatus == .playing
    }

    /// Waits for a new item (not `previous`) to be showing picture.
    private func awaitPicture(replacing previous: AVPlayerItem?) async -> Bool {
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let tileID else { return false }
            if let item = BlackoutPlayers.shared.player(for: tileID)?.currentItem,
               item !== previous, isPlaying() {
                try? await Task.sleep(for: .milliseconds(2500))
                return !Task.isCancelled
            }
        }
        return false
    }

    /// Four frames about 0.7 s apart, and a lazy text read of the last one.
    private func sampleNow() async -> FrameSample? {
        guard let tileID,
              let item = BlackoutPlayers.shared.player(for: tileID)?.currentItem else { return nil }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        defer { item.remove(output) }

        var frames: [LumaFrame] = []
        var last: CGImage?
        for i in 0..<4 {
            if i > 0 { try? await Task.sleep(for: .milliseconds(700)) }
            guard let image = await grab(output), let frame = Self.luma(image) else { return nil }
            frames.append(frame)
            last = image
        }
        guard let last else { return nil }
        return FrameSample(frames: frames, readText: { await Self.readText(last) })
    }

    private func grab(_ output: AVPlayerItemVideoOutput) async -> CGImage? {
        for _ in 0..<15 {
            if Task.isCancelled { return nil }
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                let image = CIImage(cvPixelBuffer: buffer)
                return imageContext.createCGImage(image, from: image.extent)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func luma(_ image: CGImage, width: Int = 96, height: Int = 54) -> LumaFrame? {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? LumaFrame(width: width, height: height, luma: bytes) : nil
    }

    /// On-device text recognition. A failure reads as "no words".
    private nonisolated static func readText(_ image: CGImage) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                do {
                    try VNImageRequestHandler(cgImage: image).perform([request])
                    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.joined(separator: " "))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func say(_ text: String?, for seconds: Double = 0) {
        clearTask?.cancel()
        message = text
        guard text != nil, seconds > 0 else { return }
        clearTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self.message = nil }
        }
    }
}

/// Sits over the player: follows the sole tile and draws the status line.
struct BlackoutCheckOverlay: View {
    @ObservedObject private var store = MultiviewStore.shared
    @ObservedObject private var check = BlackoutCheck.shared

    private var soleTile: MultiviewTile? {
        guard store.tiles.count == 1, store.sessionEngine != .mpv else { return nil }
        return store.tiles.first
    }

    var body: some View {
        VStack {
            if let message = check.message {
                Text(message)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .padding(.top, 60)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .task(id: soleTile.map { "\($0.id)|\($0.item.id)" }) {
            if let tile = soleTile {
                await check.watch(tile: tile)
            } else {
                check.detach()
                BlackoutPin.shared.clear()
            }
        }
        .onChange(of: soleTile?.streamURL) { _, url in
            if let url { check.tileURLChanged(url) }
        }
    }
}

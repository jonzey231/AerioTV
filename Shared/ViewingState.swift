import Foundation

/// Whether anything is actually playing right now, so automatic guide and
/// library work can hold on low-memory Apple TVs. Ported from Android
/// core/playback/ViewingState.kt plus EpgSweepGate.heldForViewing (e927bd4c).
///
/// Measured 2026-12-14 on a Chromecast HD (1.4 GB): audio underruns and video
/// gaps up to 1 s while the launch guide refresh and save ran under live
/// playback, none once they finished. An Apple TV HD has 2 GB.
///
/// "Playing" follows the system Now Playing state the player publishes
/// (NowPlayingBridge): playing or buffering counts (a tune or a rebuffer needs
/// the box most), paused and stopped do not. A Multiview session counts while
/// it is up. A manual Refresh never waits on this.
@MainActor
enum ViewingState {

    /// Same threshold Android uses for a small box.
    nonisolated static let lowMemoryBytes: UInt64 = 3 * 1024 * 1024 * 1024

    /// Which devices hold background work while viewing: TVs with little
    /// memory (Android holds on TVs only, too).
    nonisolated static func holdsOn(isTV: Bool, physicalMemory: UInt64) -> Bool {
        isTV && physicalMemory < lowMemoryBytes
    }

    /// Decided once per launch.
    nonisolated static let holdWhileViewing: Bool = {
        #if os(tvOS)
        let isTV = true
        #else
        let isTV = false
        #endif
        return holdsOn(isTV: isTV, physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }()

    /// The player's Now Playing state is playing or buffering.
    private static var bridgePlaying = false

    /// Called by NowPlayingBridge whenever it sets the system playback state.
    static func noteBridgePlaying(_ playing: Bool) {
        guard playing != bridgePlaying else { return }
        bridgePlaying = playing
        if holdWhileViewing { debugLog("[VIEWING] playing=\(playing)") }
    }

    /// A player is up and playing. The player check guards against a missed
    /// teardown wedging the hold for the life of the process.
    static var isViewing: Bool {
        let session = PlayerSession.shared.mode
        if session == .multiview { return true }
        let playerUp = session != .idle || NowPlayingManager.shared.playingItem != nil
        return bridgePlaying && playerUp
    }

    /// True while an automatic guide or library refresh must wait.
    static var heldForViewing: Bool {
        holdWhileViewing && isViewing
    }

    /// Suspends an automatic refresh of an already stored guide or library
    /// until playback ends. No ceiling: the stored data stays on screen.
    static func awaitViewingOver(_ what: String) async {
        guard heldForViewing else { return }
        debugLog("[VIEWING] holding \(what) while playing")
        while heldForViewing, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
        }
        debugLog("[VIEWING] resuming \(what)")
    }
}

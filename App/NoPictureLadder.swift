import Foundation

/// What a live tile does when the stall watchdog reports sound with no
/// picture ("ready but no renderable video": the item is ready, it plays,
/// and it has no video size).
///
/// Why this exists. That verdict used to fall straight into the standing
/// retry (15 s, 30 s, then every 60 s for as long as the tile is mounted).
/// A stream this device cannot draw fails the same way on every open, so
/// each lap played a few seconds of sound under "Reconnecting..." and the
/// viewer was never told that the app had nothing left to try.
///
/// The rule (Android's NoFrameHealLadder): a bounded number of fresh
/// pipelines, then a card that says so and waits. The card never retries by
/// itself, because a retry is a new tune and a new tune runs this ladder
/// again, without end. Retry on the card and a channel change start over.
///
/// Only this reason. Every other live failure keeps the standing retry: its
/// cause (server down, no network, a stream that ended) can clear by itself.
enum NoPictureLadder {

    enum Step: Equatable {
        /// Tear the pipeline down and open the channel again.
        case freshPipeline
        /// Stop, show the card, wait for Retry or a channel change.
        case card
    }

    /// Fresh pipelines tried before the card. Two, as on Android (a reload,
    /// then a rebuilt player) and as this tile's other fast retries.
    static let freshPipelines = 2

    /// The watchdog's wording for sound with no picture.
    static func applies(_ reason: String) -> Bool {
        reason.contains("no renderable video")
    }

    /// The step for `reason` with `attempts` fresh pipelines already spent
    /// on this tune; nil when the reason is not this ladder's. A channel
    /// change, Retry, or a picture with a known size starts over at 0.
    static func next(reason: String, attempts: Int) -> Step? {
        guard applies(reason) else { return nil }
        return attempts < freshPipelines ? .freshPipeline : .card
    }
}

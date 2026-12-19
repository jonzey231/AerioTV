import Foundation

/// When the TMDB art pass yields to playback.
///
/// The pass walks the whole VOD catalog, one TMDB lookup at a time, and
/// nothing stopped it during playback. On the Android twin with a
/// 133k-movie library (Chromecast HD, 2026-12-19) it ran through 3.5 hours
/// of live TV, about 100 lookups every 30 s. So the catalog walk waits while
/// anything plays and goes on from the same title after. The priority titles
/// (the rows on screen) still resolve, so browsing with the mini player up
/// keeps filling posters. Same rule as Android's TmdbArtPlaybackHold.
enum TMDBArtPlaybackHold {
    /// How often a held pass checks whether playback has ended.
    static let pollSeconds: Double = 5

    static func mustWait(isPriority: Bool, playbackActive: Bool) -> Bool {
        !isPriority && playbackActive
    }
}

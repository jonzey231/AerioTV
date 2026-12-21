import Foundation

/// Reads Jellyfin answers (the fixtures' README names the servers they were recorded from): the ones
/// it shares with Emby (`MediaBrowserParser`), Quick Connect and intro segments.
/// Ported from the Android app (core/media/jellyfin/JellyfinParser.kt).
enum JellyfinParser: MediaBrowserParser {
    static let unnamed = "Jellyfin"

    /// A new Quick Connect code (`POST /QuickConnect/Initiate`).
    static func code(_ body: String) -> JellyfinCode? {
        guard let o = root(body), let code = o.str("Code"), let secret = o.str("Secret") else { return nil }
        return JellyfinCode(code: code, secret: secret)
    }

    /// Whether a code has been approved (`GET /QuickConnect/Connect`).
    static func approved(_ body: String) -> Bool { root(body)?.flag("Authenticated") == true }

    /// Whether the server offers Quick Connect (`GET /QuickConnect/Enabled`): a bare `true` or `false`.
    static func enabled(_ body: String) -> Bool? {
        switch body.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// The first intro (`GET /MediaSegments/{id}`).
    static func introSegment(_ body: String) -> IntroMarker? {
        guard let intro = root(body)?.objects("Items").first(where: { $0.str("Type") == "Intro" }),
              let from = intro.int64("StartTicks"), let to = intro.int64("EndTicks"), to > from else { return nil }
        return IntroMarker(startMs: from / ticksPerMs, endMs: to / ticksPerMs)
    }
}

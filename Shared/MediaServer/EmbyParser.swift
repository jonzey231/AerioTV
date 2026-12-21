import Foundation

/// Reads Emby answers (the fixtures' README says where each shape comes from): the ones it shares
/// with Jellyfin (`MediaBrowserParser`), intros kept as chapters, and Emby Connect.
/// Ported from the Android app (core/media/emby/EmbyParser.kt).
enum EmbyParser: MediaBrowserParser {
    static let unnamed = "Emby"

    /// The intro, from an item read with its chapters.
    static func intro(_ body: String) -> IntroMarker? {
        guard let o = root(body) else { return nil }
        var chapters = o.objects("Chapters")
        if chapters.isEmpty { chapters = o.objects("MediaSources").first?.objects("Chapters") ?? [] }
        func at(_ marker: String) -> Int64? {
            chapters.first { $0.str("MarkerType") == marker }?.int64("StartPositionTicks")
        }
        guard let from = at("IntroStart"), let to = at("IntroEnd"), to > from else { return nil }
        return IntroMarker(startMs: from / ticksPerMs, endMs: to / ticksPerMs)
    }

    // MARK: Emby Connect

    /// A new code (`POST /service/pin`).
    static func pinCreated(_ body: String) -> EmbyPin? {
        guard let o = root(body), let code = o.str("Pin"), let device = o.str("DeviceId") else { return nil }
        return EmbyPin(code: code, deviceId: device)
    }

    /// Whether the code has been entered: true, false, or nil once it has expired or on a bad answer.
    static func pinConfirmed(_ body: String) -> Bool? {
        guard let o = root(body), !o.flag("IsExpired") else { return nil }
        return o.flag("IsConfirmed")
    }

    /// The account behind an entered code (`POST /service/pin/authenticate`).
    static func pinExchanged(_ body: String) -> EmbyConnectAccount? {
        guard let o = root(body), let id = o.str("UserId"), let token = o.str("AccessToken") else { return nil }
        return EmbyConnectAccount(userId: id, token: token)
    }

    /// The servers an account can use (`GET /service/servers`), a bare array.
    static func connectServers(_ body: String) -> [EmbyConnectServer]? {
        rows(body)?.compactMap { o in
            let remote = o.str("Url"), local = o.str("LocalAddress")
            guard let id = o.str("SystemId"), let key = o.str("AccessKey"), local != nil || remote != nil else { return nil }
            return EmbyConnectServer(id: id, name: o.str("Name") ?? "Emby", localAddress: local, remoteAddress: remote, accessKey: key)
        }
    }

    /// The server's own user and token for a Connect account (`GET /Connect/Exchange`).
    static func connectExchanged(_ body: String) -> (userId: String, token: String)? {
        guard let o = root(body), let id = o.str("LocalUserId"), let token = o.str("AccessToken") else { return nil }
        return (id, token)
    }
}

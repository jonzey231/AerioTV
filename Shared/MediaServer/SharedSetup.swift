import Foundation

/// The media server setup that travels between devices: the `mediaServers` category of Dispatcharr
/// Sync (docs/DispatcharrSyncSchema.md section 4.14). No sign-ins and nothing platform-specific:
/// Dispatcharr Sync adds a profile's Plex sign-in beside it (`plexAccount`), and carries its Emby
/// sign-in in a category of its own (`embyAccount`, section 4.15). Neither is ever stored here.
/// Each part carries the time it was last changed (Unix seconds), so the newest change wins part by
/// part and a disconnect stays disconnected. Fields this version does not know are kept.
/// Ported from the Android app (core/media/share/SharedSetup.kt).
enum SharedSetup {
    typealias Doc = [String: Any]

    static let plex = "plex"
    static let seerr = "seerr"
    static let perProfile = "perProfile"
    static let plexAccount = "plexAccount"
    static let emby = "emby"
    /// Which sign-in the request server takes, beside `seerr`, which older apps rewrite without it.
    static let seerrSignIn = "seerrSignIn"
    static let embyAccount = "embyAccount"
    private static let changed = "changedAt"
    private static let removedKey = "removed"
    private static let known: [String: Set<String>] = [
        "plex": ["serverId", "serverName", "libraries", removedKey, changed],
        "seerr": ["url", removedKey, changed],
        // Per device on Apple as on Android; an older copy may still hold them and they are kept.
        "notifyReady": ["on", changed],
        "playlistWatch": ["on", changed],
        "perProfile": ["on", changed],
        "emby": ["serverId", "serverName", "libraries", removedKey, changed],
        "seerrSignIn": ["kind", changed],
        "embyAccount": ["token", "userId", "userName", "serverId", "serverName", "address", "libraries",
                        "seerrSession", removedKey, changed],
        "plexAccount": ["token", "name", "hasPass", "serverId", "libraries", removedKey, changed],
    ]

    /// One profile's Plex sign-in as it travels under that profile's own Dispatcharr user.
    struct Account: Equatable {
        let token: String
        let name: String
        let hasPass: Bool
        let serverId: String?
        let libraries: Set<String>?
    }

    static func accountEntry(_ value: Account, changedAt: Int64) -> Doc {
        var o: Doc = ["token": value.token, "name": value.name, "hasPass": value.hasPass, changed: changedAt]
        if let id = value.serverId { o["serverId"] = id }
        if let libs = value.libraries { o["libraries"] = libs.sorted() }
        return o
    }

    /// nil for a sign-out or a part with no token.
    static func account(_ part: Doc) -> Account? {
        if part[removedKey] as? Bool == true { return nil }
        guard let token = part.str("token") else { return nil }
        let libs = (part["libraries"] as? [Any])?.compactMap { $0 as? String }
        return Account(token: token, name: part.str("name") ?? "", hasPass: part["hasPass"] as? Bool ?? false,
                       serverId: part.str("serverId"), libraries: libs.map(Set.init))
    }

    /// One profile's Emby sign-in as it travels: the token the server returned (never a password),
    /// the server's address, and the request server's session when that was signed in to with it.
    struct EmbyAccount: Equatable, CustomStringConvertible {
        let token: String
        let userId: String
        let userName: String
        let serverId: String
        let serverName: String
        let address: String
        let libraries: Set<String>?
        var seerrSession: String? = nil

        /// Never print the token, the address or the session.
        var description: String { "EmbyAccount(server \(serverId))" }
    }

    static func embyAccountEntry(_ value: EmbyAccount, changedAt: Int64) -> Doc {
        var o: Doc = ["token": value.token, "userId": value.userId, "userName": value.userName,
                      "serverId": value.serverId, "serverName": value.serverName, "address": value.address,
                      changed: changedAt]
        if let libs = value.libraries { o["libraries"] = libs.sorted() }
        if let session = value.seerrSession { o["seerrSession"] = session }
        return o
    }

    /// nil for a sign-out, or a part missing what a sign-in needs.
    static func embyAccount(_ part: Doc) -> EmbyAccount? {
        if part[removedKey] as? Bool == true { return nil }
        guard let token = part.str("token"), let user = part.str("userId"),
              let server = part.str("serverId"), let address = part.str("address") else { return nil }
        let libs = (part["libraries"] as? [Any])?.compactMap { $0 as? String }
        return EmbyAccount(token: token, userId: user, userName: part.str("userName") ?? "", serverId: server,
                           serverName: part.str("serverName") ?? "Emby", address: address,
                           libraries: libs.map(Set.init), seerrSession: part.str("seerrSession"))
    }

    /// Whether another device's sign-in (or sign-out) is taken over this one's: it is newer, or
    /// nothing was ever set here.
    static func takes(remoteAt: Int64, localAt: Int64, signedInHere: Bool) -> Bool {
        remoteAt > localAt || (!signedInHere && localAt == 0)
    }

    static func changedAt(_ part: Doc) -> Int64 { stamp(part) }
    static func isSignOut(_ part: Doc) -> Bool { part[removedKey] as? Bool == true }
    static func flagEntry(_ on: Bool, changedAt: Int64) -> Doc { ["on": on, changed: changedAt] }
    /// A part's "on", or nil when it is not set. An older or other app may send it as text.
    static func flag(_ doc: Doc, part: String) -> Bool? {
        switch (doc[part] as? Doc)?["on"] {
        case let on as Bool: return on
        case let text as String:
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default: return nil
        }
    }

    static let plexPrompt = "Sign in to Plex to watch your library and see your own history."

    /// Whether to ask a profile to sign in to Plex: the household uses it and this profile has not yet.
    static func asksForPlex(household: Bool, signedIn: Bool, isChild: Bool, dismissed: Bool) -> Bool {
        household && !signedIn && !isChild && !dismissed
    }

    struct Plex: Equatable {
        let serverId: String
        let serverName: String
        /// nil means all of the server's libraries.
        let libraries: Set<String>?
    }

    static func plexEntry(_ value: Plex, changedAt: Int64) -> Doc {
        var o: Doc = ["serverId": value.serverId, "serverName": value.serverName, changed: changedAt]
        if let libs = value.libraries { o["libraries"] = libs.sorted() }
        return o
    }

    /// The Emby server and library choice, like `Plex`.
    static func embyEntry(_ value: Plex, changedAt: Int64) -> Doc { plexEntry(value, changedAt: changedAt) }

    static func seerrSignInEntry(kind: String, changedAt: Int64) -> Doc { ["kind": kind, changed: changedAt] }

    static func seerrEntry(url: String, changedAt: Int64) -> Doc { ["url": url, changed: changedAt] }
    static func removedEntry(changedAt: Int64) -> Doc { [removedKey: true, changed: changedAt] }

    static func with(_ doc: Doc, part: String, value: Doc) -> Doc { merge(doc, [part: value]) }

    /// The newer change of each part. The order of the two documents does not matter.
    static func merge(_ a: Doc, _ b: Doc) -> Doc {
        var out: Doc = [:]
        for name in Set(a.keys).union(b.keys) {
            switch (a[name], b[name]) {
            case (nil, let r?): out[name] = r
            case (let l?, nil): out[name] = l
            case (let l?, let r?):
                guard let lo = l as? Doc, let ro = r as? Doc else { out[name] = newer(l, r); break }
                let leftWins = isNewer(lo, than: ro)
                let winner = leftWins ? lo : ro
                let loser = leftWins ? ro : lo
                // Unknown fields survive; a known field the winner lacks is gone.
                var merged = loser.filter { !(known[name] ?? []).contains($0.key) }
                for (k, v) in winner { merged[k] = v }
                out[name] = merged
            default: break
            }
        }
        return out
    }

    private static func newer(_ l: Any, _ r: Any) -> Any {
        guard let lo = l as? Doc, let ro = r as? Doc else { return text(l) >= text(r) ? l : r }
        return isNewer(lo, than: ro) ? lo : ro
    }

    /// Later `changedAt` wins; equal times fall back to the text so both devices pick the same one.
    private static func isNewer(_ l: Doc, than r: Doc) -> Bool {
        let lc = stamp(l), rc = stamp(r)
        if lc != rc { return lc > rc }
        return text(l) >= text(r)
    }

    private static func stamp(_ o: Doc) -> Int64 { o.int64(changed) ?? 0 }

    private static func text(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(["v": v]),
              let d = try? JSONSerialization.data(withJSONObject: ["v": v], options: [.sortedKeys]) else { return "\(v)" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    static func isRemoved(_ doc: Doc, part: String) -> Bool { (doc[part] as? Doc)?[removedKey] as? Bool == true }

    static func plexOf(_ doc: Doc) -> Plex? { choice(doc, part: plex) }

    static func embyOf(_ doc: Doc) -> Plex? { choice(doc, part: emby) }

    /// "Plex" or "Emby"; nil when not known (Plex). A kind older than the `seerr` part was written
    /// for an earlier request server, by an app that does not write kinds.
    static func seerrKind(_ doc: Doc) -> String? {
        guard let part = doc[seerrSignIn] as? Doc else { return nil }
        if stamp(part) < ((doc[seerr] as? Doc).map(stamp) ?? 0) { return nil }
        return part.str("kind")
    }

    private static func choice(_ doc: Doc, part: String) -> Plex? {
        if isRemoved(doc, part: part) { return nil }
        guard let o = doc[part] as? Doc, let id = o.str("serverId") else { return nil }
        let libs = (o["libraries"] as? [Any])?.compactMap { $0 as? String }
        return Plex(serverId: id, serverName: o.str("serverName") ?? "", libraries: libs.map(Set.init))
    }

    static func seerrURL(_ doc: Doc) -> String? {
        isRemoved(doc, part: seerr) ? nil : (doc[seerr] as? Doc)?.str("url")
    }

    static func equal(_ a: Doc, _ b: Doc) -> Bool { text(a) == text(b) }

    /// Whether two parts hold the same thing. A missing part equals only a missing part.
    static func samePart(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return text(x) == text(y)
        default: return false
        }
    }
}

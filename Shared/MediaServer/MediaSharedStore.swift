import Foundation

/// This device's copy of the shared media server setup (see `SharedSetup`), kept in UserDefaults so
/// Dispatcharr Sync sees it change. It holds what the person changed here and what arrived from
/// another device. A setup made before this existed has no stamp; `current` adds it with stamp 0.
/// Foundation only.
enum MediaSharedStore {
    static let documentKey = "mediaServer.shared.v1"
    static let configKey = "mediaServer.config.v1"

    static func loadConfig(_ defaults: UserDefaults = .standard) -> MediaServerConfig {
        guard let data = defaults.data(forKey: configKey),
              let config = try? JSONDecoder().decode(MediaServerConfig.self, from: data) else { return MediaServerConfig() }
        return config
    }

    static func stored(_ defaults: UserDefaults = .standard) -> SharedSetup.Doc {
        guard let text = defaults.string(forKey: documentKey), let data = text.data(using: .utf8),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? SharedSetup.Doc else { return [:] }
        return doc
    }

    static func save(_ doc: SharedSetup.Doc, _ defaults: UserDefaults = .standard) {
        guard JSONSerialization.isValidJSONObject(doc),
              let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        if defaults.string(forKey: documentKey) != text { defaults.set(text, forKey: documentKey) }
    }

    /// What this device would send: what it has recorded, plus anything set up before this existed.
    static func current(_ defaults: UserDefaults = .standard) -> SharedSetup.Doc {
        let config = loadConfig(defaults)
        var doc = stored(defaults)
        if let id = config.plexServerId, doc[SharedSetup.plex] == nil {
            let here = SharedSetup.Plex(serverId: id, serverName: config.plexServerName ?? "",
                                        libraries: config.plexLibraries.map { Set($0) })
            doc = SharedSetup.with(doc, part: SharedSetup.plex, value: SharedSetup.plexEntry(here, changedAt: 0))
        }
        for kind in ServerKind.userKinds {
            let account = config[kind], part = SharedSetup.part(kind)
            guard let id = account.serverId, doc[part] == nil else { continue }
            let here = SharedSetup.Plex(serverId: id, serverName: account.serverName ?? "", libraries: account.libraries.map { Set($0) })
            doc = SharedSetup.with(doc, part: part, value: SharedSetup.plexEntry(here, changedAt: 0))
        }
        if let kind = config.seerrKind, config.seerrURL != nil, doc[SharedSetup.seerr] == nil, doc[SharedSetup.seerrSignIn] == nil {
            doc = SharedSetup.with(doc, part: SharedSetup.seerrSignIn, value: SharedSetup.seerrSignInEntry(kind: kind, changedAt: 0))
        }
        if let url = config.seerrURL, doc[SharedSetup.seerr] == nil {
            doc = SharedSetup.with(doc, part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: url, changedAt: 0))
        }
        if doc[SharedSetup.perProfile] == nil, defaults.bool(forKey: "mediaServer.perProfile.v1") {
            doc = SharedSetup.with(doc, part: SharedSetup.perProfile, value: SharedSetup.flagEntry(true, changedAt: 0))
        }
        return doc
    }

    /// Records one part as changed here, now: after whatever is stored for it, so it is never lost.
    static func record(part: String, value: SharedSetup.Doc, _ defaults: UserDefaults = .standard) {
        let doc = current(defaults)
        save(SharedSetup.with(doc, part: part, value: SharedSetup.after(doc, part: part, value: value)), defaults)
    }

    /// A fingerprint of what would be sent, so a change here is seen as a change.
    static func signature(_ defaults: UserDefaults = .standard) -> String {
        let doc = current(defaults)
        guard JSONSerialization.isValidJSONObject(doc),
              let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return "" }
        // Each profile's sign-in is sent with that profile, so its changes count too.
        return (String(data: data, encoding: .utf8) ?? "") + stamps(defaults) { $0.plexChangedAt }.joined(separator: ",")
    }

    /// The same for the sign-ins the `mediaServerAccounts` category carries. Empty until someone
    /// signs in to one.
    static func accountsSignature(_ defaults: UserDefaults = .standard) -> String {
        ServerKind.userKinds.flatMap { kind in
            // Emby's came first and is not named, so nothing is sent again after an update.
            stamps(defaults) { $0[kind].changedAt }.filter { !$0.hasSuffix("=0") }.map { kind == .emby ? $0 : "\(kind.id) \($0)" }
        }.joined(separator: ",")
    }

    private static func stamps(_ defaults: UserDefaults, _ stamp: (MediaServerConfig) -> Int64) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(configKey) }.sorted().map { key in
            let config = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(MediaServerConfig.self, from: $0) }
            return "\(key)=\(config.map(stamp) ?? 0)"
        }
    }

    /// The parts of `after` that differ from `before`.
    static func changedParts(before: SharedSetup.Doc, after: SharedSetup.Doc) -> Set<String> {
        Set(after.keys.filter { !SharedSetup.samePart(after[$0], before[$0]) })
    }
}

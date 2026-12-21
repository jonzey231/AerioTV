// The synced media server setup beyond the shared fixtures: sign-ins that travel per profile, the
// Dispatcharr Sync wire object, this device's stored copy, and the saved config.

import Foundation

func syncTests() {
    // MARK: A profile's Plex sign-in
    let account = SharedSetup.Account(token: "fake-token", name: "Nick", hasPass: true, serverId: "srv-1", libraries: ["2", "1"])
    let entry = SharedSetup.accountEntry(account, changedAt: 1_766_000_000_000)
    eq(entry["libraries"] as? [String], ["1", "2"], "account entry: libraries sorted")
    eq(SharedSetup.account(entry), account, "account entry round trip")
    eq(SharedSetup.changedAt(entry), 1_766_000_000_000, "account entry: its time")
    let bare = SharedSetup.accountEntry(.init(token: "t", name: "", hasPass: false, serverId: nil, libraries: nil), changedAt: 5)
    check(bare["serverId"] == nil && bare["libraries"] == nil, "account entry: nothing for no server and all libraries")
    eq(SharedSetup.account(bare)?.libraries, nil, "account: all libraries")
    check(SharedSetup.account(SharedSetup.removedEntry(changedAt: 9)) == nil, "account: a sign-out")
    check(SharedSetup.isSignOut(SharedSetup.removedEntry(changedAt: 9)), "a sign-out reads as one")
    check(!SharedSetup.isSignOut(entry), "a sign-in is not a sign-out")
    check(SharedSetup.account(["name": "No token", "changedAt": 1]) == nil, "account: no token")
    eq(SharedSetup.account(["token": "t", "hasPass": "yes", "libraries": ["1", 2] as [Any]])?.libraries, ["1"], "account: odd values read safely")
    eq(SharedSetup.account(["token": "t", "hasPass": "yes"])?.hasPass, false, "account: a pass that is not a flag")
    eq(SharedSetup.changedAt(["changedAt": "77"]), 77, "a time sent as text")
    eq(SharedSetup.changedAt([:]), 0, "no time is the oldest")

    // A newer sign-out on another device wins; an older one does not undo a sign-in.
    let signedIn: SharedSetup.Doc = [SharedSetup.plexAccount: entry]
    let signedOutLater = SharedSetup.with(signedIn, part: SharedSetup.plexAccount, value: SharedSetup.removedEntry(changedAt: 1_766_000_000_001))
    check(SharedSetup.isRemoved(signedOutLater, part: SharedSetup.plexAccount), "a later sign-out wins")
    let signedOutEarlier = SharedSetup.merge(signedIn, [SharedSetup.plexAccount: SharedSetup.removedEntry(changedAt: 1)])
    eq((signedOutEarlier[SharedSetup.plexAccount] as? SharedSetup.Doc).flatMap(SharedSetup.account)?.token, "fake-token", "an older sign-out loses")

    // MARK: Merging, beyond the fixtures
    // Equal times: the same pick on both devices, whichever merges.
    let left: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://a.example.test", changedAt: 10)]
    let right: SharedSetup.Doc = ["seerr": SharedSetup.seerrEntry(url: "https://b.example.test", changedAt: 10)]
    eq(SharedSetup.seerrURL(SharedSetup.merge(left, right)), SharedSetup.seerrURL(SharedSetup.merge(right, left)), "a tie picks the same part both ways")
    // A known field the newer part lacks is gone; an unknown one stays.
    let older: SharedSetup.Doc = ["plex": ["serverId": "s1", "serverName": "Old", "libraries": ["1"], "extra": 1, "changedAt": 1] as SharedSetup.Doc]
    let newer: SharedSetup.Doc = ["plex": ["serverId": "s2", "changedAt": 2] as SharedSetup.Doc]
    let m = SharedSetup.merge(older, newer)
    eq(SharedSetup.plexOf(m)?.serverName, "", "a known field the newer part lacks is gone")
    eq(SharedSetup.plexOf(m)?.libraries, nil, "libraries the newer part lacks mean all")
    eq((m["plex"] as? SharedSetup.Doc)?["extra"] as? Int, 1, "an unknown field survives")
    // Parts that are not objects: the larger text wins, the same both ways.
    let odd1: SharedSetup.Doc = ["future": "b"], odd2: SharedSetup.Doc = ["future": "a"]
    eq(SharedSetup.merge(odd1, odd2)["future"] as? String, "b", "a plain value part")
    eq(SharedSetup.merge(odd2, odd1)["future"] as? String, "b", "a plain value part, other order")
    let mixed1: SharedSetup.Doc = ["future": ["x": 1, "changedAt": 3] as SharedSetup.Doc]
    check(SharedSetup.equal(SharedSetup.merge(mixed1, odd1), SharedSetup.merge(odd1, mixed1)), "an object against a plain value")
    check(SharedSetup.samePart(nil, nil), "two missing parts are the same")
    check(!SharedSetup.samePart(nil, entry), "a missing part differs from one that is there")
    check(!SharedSetup.samePart(entry, nil), "a part differs from a missing one")
    check(SharedSetup.samePart(entry, SharedSetup.accountEntry(account, changedAt: 1_766_000_000_000)), "the same part")
    check(!SharedSetup.equal(left, right), "different documents")
    eq(SharedSetup.flag([SharedSetup.perProfile: SharedSetup.flagEntry(false, changedAt: 1)], part: SharedSetup.perProfile), false, "a flag that is off")
    eq(SharedSetup.flag([SharedSetup.perProfile: ["on": "FALSE"] as SharedSetup.Doc], part: SharedSetup.perProfile), false, "off as text")
    eq(SharedSetup.flag([SharedSetup.perProfile: ["on": "maybe"] as SharedSetup.Doc], part: SharedSetup.perProfile), nil, "text that is not a flag")
    let onAsOne = (try? JSONSerialization.jsonObject(with: Data(#"{"perProfile":{"on":1}}"#.utf8))) as? SharedSetup.Doc ?? [:]
    eq(SharedSetup.flag(onAsOne, part: SharedSetup.perProfile), true, "on as 1")
    eq(SharedSetup.plexPrompt, "Sign in to Plex to watch your library and see your own history.", "the sign-in prompt")

    // MARK: The Dispatcharr Sync wire object
    let full: SharedSetup.Doc = [
        "plex": SharedSetup.plexEntry(.init(serverId: "srv-1", serverName: "Basement", libraries: ["1"]), changedAt: 4_294_967_296_001),
        "seerr": SharedSetup.seerrEntry(url: "https://requests.example.test", changedAt: 1),
        "perProfile": SharedSetup.flagEntry(true, changedAt: 2),
        "plexAccount": entry,
        "jellyfin": ["serverId": "jf-1", "somethingNew": [1, 2, 3], "nested": ["x": NSNull()]] as SharedSetup.Doc,
    ]
    guard let wire = MediaSyncWire.object(full) else { check(false, "the setup becomes a wire object"); return }
    let back = MediaSyncWire.doc(wire)
    check(SharedSetup.equal(back, full), "the wire object round trips, unknown parts and nulls included")
    eq(SharedSetup.changedAt(back["plex"] as? SharedSetup.Doc ?? [:]), 4_294_967_296_001, "a time past 32 bits survives the wire")
    eq(SharedSetup.flag(back, part: SharedSetup.perProfile), true, "a flag survives the wire as a flag")
    eq(MediaSyncWire.object(back), wire, "the wire object is stable")
    check(MediaSyncWire.object(["when": Date()]) == nil, "a value JSON cannot hold is no wire object")
    check(MediaSyncWire.doc(DsyncObject()).isEmpty, "an empty wire object is an empty setup")

    // MARK: This device's stored copy
    let suite = "aerio.media-sync-tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    eq(MediaSharedStore.loadConfig(defaults), MediaServerConfig(), "no config saved")
    defaults.set(Data("not json".utf8), forKey: MediaSharedStore.configKey)
    eq(MediaSharedStore.loadConfig(defaults), MediaServerConfig(), "a broken config reads as none")
    defaults.set("{", forKey: MediaSharedStore.documentKey)
    check(MediaSharedStore.stored(defaults).isEmpty, "a broken stored copy reads as none")
    defaults.set("[1,2]", forKey: MediaSharedStore.documentKey)
    check(MediaSharedStore.stored(defaults).isEmpty, "a stored copy of the wrong shape reads as none")
    defaults.removeObject(forKey: MediaSharedStore.documentKey)
    defaults.removeObject(forKey: MediaSharedStore.configKey)
    MediaSharedStore.save(["bad": Date()], defaults)
    eq(defaults.string(forKey: MediaSharedStore.documentKey), nil, "a setup JSON cannot hold is not saved")
    MediaSharedStore.save(full, defaults)
    let savedText = defaults.string(forKey: MediaSharedStore.documentKey)
    check(SharedSetup.equal(MediaSharedStore.stored(defaults), full), "saved and read back")
    MediaSharedStore.save(full, defaults)
    eq(defaults.string(forKey: MediaSharedStore.documentKey), savedText, "saving the same setup writes the same text")
    defaults.removeObject(forKey: MediaSharedStore.documentKey)

    // A setup made before sharing existed, with per profile sign-ins on.
    var cfg = MediaServerConfig()
    cfg.plexServerId = "s1"; cfg.plexLibraries = ["3", "1"]
    defaults.set(try! JSONEncoder().encode(cfg), forKey: MediaSharedStore.configKey)
    defaults.set(true, forKey: "mediaServer.perProfile.v1")
    let legacy = MediaSharedStore.current(defaults)
    eq(SharedSetup.plexOf(legacy)?.serverName, "", "an old setup with no server name")
    eq(SharedSetup.plexOf(legacy)?.libraries, ["1", "3"], "an old setup's libraries")
    eq(SharedSetup.changedAt(legacy["plex"] as? SharedSetup.Doc ?? [:]), 0, "an old setup is the oldest change")
    eq(SharedSetup.flag(legacy, part: SharedSetup.perProfile), true, "per profile sign-ins from before sharing")
    check(SharedSetup.seerrURL(legacy) == nil, "no request server set up")
    // Each profile's own config counts toward the signature.
    let sigBefore = MediaSharedStore.signature(defaults)
    var profileCfg = MediaServerConfig()
    profileCfg.plexChangedAt = 123
    defaults.set(try! JSONEncoder().encode(profileCfg), forKey: MediaSharedStore.configKey + "@prof:p1")
    let sigAfter = MediaSharedStore.signature(defaults)
    check(sigBefore != sigAfter, "a profile's sign-in change changes the signature")
    check(sigAfter.contains("@prof:p1=123"), "the signature names the profile's change")
    eq(MediaSharedStore.changedParts(before: legacy, after: legacy), [], "nothing changed")
    eq(MediaSharedStore.changedParts(before: [:], after: legacy), Set(legacy.keys), "everything is new")
    eq(MediaSharedStore.changedParts(before: legacy, after: [:]), [], "parts only gone are not reported as changed")
    defaults.removePersistentDomain(forName: suite)

    // MARK: The saved config
    var config = MediaServerConfig()
    check(!config.plexConnected && !config.seerrConnected, "a new config is connected to nothing")
    check(config.notifyReady && config.playlistWatch, "per device switches start on")
    config.plexAccountName = "Nick"; config.plexAccountHasPass = true; config.plexServerId = "s"; config.plexServerName = "Home"
    config.plexConnections = [PlexConnection(uri: "https://h", local: true, relay: false)]
    config.plexLibraries = ["1"]; config.plexChangedAt = 5; config.seerrURL = "https://r"; config.seerrHomeURL = "http://192.168.1.5:5055"
    config.seerrChangedAt = 6; config.notifyReady = false; config.playlistWatch = false
    check(config.plexConnected && config.seerrConnected, "connected to both")
    let decoded = try? JSONDecoder().decode(MediaServerConfig.self, from: JSONEncoder().encode(config))
    eq(decoded, config, "config round trip")
    let old = try? JSONDecoder().decode(MediaServerConfig.self, from: Data(#"{"plexServerId":"s1","plexServerName":"Home","future":{"x":1}}"#.utf8))
    eq(old?.plexServerId, "s1", "a config missing later fields still reads")
    eq(old?.notifyReady, true, "a missing switch takes its default")
    eq(old?.plexConnections, [], "missing addresses read as none")
    eq(try? JSONDecoder().decode(MediaServerConfig.self, from: Data("{}".utf8)), MediaServerConfig(), "an empty config")
    check((try? JSONDecoder().decode(MediaServerConfig.self, from: Data(#"{"plexChangedAt":"soon"}"#.utf8))) == nil, "a field of the wrong type is an error")
    eq(MediaServerCopy.subtitle([.plex], seerr: true), "Plex and Seerr", "settings row: both")
    eq(MediaServerCopy.subtitle([.plex], seerr: false), "Plex", "settings row: Plex")
    eq(MediaServerCopy.subtitle([], seerr: true), "Seerr", "settings row: Seerr")
    eq(MediaServerCopy.subtitle([], seerr: false), "Not connected", "settings row: neither")
    check(MediaServerCopy.seerrFooter(via: nil) == "Find and request movies and shows. Signs in with your Plex account. At home, the home network address is tried first.", "request server footer")
    check(MediaServerCopy.seerrFooter(via: .jellyfin).contains("Signs in with your Jellyfin account; asks for its password once and never keeps it."), "with a password")
    eq([MediaServerSecretKey.plexAccount, MediaServerSecretKey.plexServer, MediaServerSecretKey.seerrSession],
       ["mediaserver.plex.account", "mediaserver.plex.server", "mediaserver.seerr.session"], "keychain names never change")
    eq(MediaSharedStore.documentKey, "mediaServer.shared.v1", "stored copy key never changes")
    eq(MediaSharedStore.configKey, "mediaServer.config.v1", "config key never changes")
}
